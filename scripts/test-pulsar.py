"""Render the Milvus chart with Helm and check the embedded MQ selection."""
import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

CHART = Path(__file__).resolve().parents[1] / "charts/milvus"


def render(*options):
    return subprocess.run(
        ["helm", "template", "example", str(CHART), *options],
        text=True, capture_output=True,
    )


class PulsarSelection(unittest.TestCase):
    def test_versions(self):
        for values, tag, layout in [
            ("", "4.0.15@sha256:", "pulsarv4"),
            ("pulsar.enabled=false", "4.0.15@sha256:", "pulsarv4"),
            ("pulsar.enabled=false,pulsarv3.enabled=false,pulsarv4.enabled=true",
             "4.0.15@sha256:", "pulsarv4"),
            ("pulsarv3.enabled=true", "3.0.7", "pulsarv3"),
            ("pulsar.enabled=true,pulsarv3.enabled=false", "2.9.5", "pulsar"),
        ]:
            with self.subTest(values=values):
                result = render("--set", values) if values else render()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"address: example-{layout}-proxy", result.stdout)
                version = {"pulsar": "2.7.8", "pulsarv3": "3.3.0", "pulsarv4": "4.8.0"}[layout]
                sets = [o for (kind, name), o in self.objects(result.stdout).items()
                        if kind == "StatefulSet" and "pulsar" in name]
                self.assertEqual(len(sets), 5)
                self.assertEqual({o["metadata"]["labels"]["chart"] for o in sets},
                                 {layout + "-" + version})
                images = [line for line in result.stdout.splitlines()
                          if "image:" in line and "apachepulsar/" in line]
                self.assertGreaterEqual(len(images), 5)
                for image in images:
                    self.assertIn("apachepulsar/pulsar:" + tag, image)

    def test_required_components(self):
        for layout in ("pulsar", "pulsarv3", "pulsarv4"):
            for role in ("broker", "proxy", "bookkeeper", "zookeeper", "autorecovery"):
                for option, message in [(f"components.{role}=false", "requires"),
                                        (f"{role}.replicaCount=0", "positive replica")]:
                    with self.subTest(layout=layout, option=option):
                        result = render("--set", f"{layout}.enabled=true,{layout}.{option}")
                        if option == "components.autorecovery=false":
                            self.assertEqual(result.returncode, 0, result.stderr)
                        else:
                            self.assertNotEqual(result.returncode, 0)
                            self.assertIn(message, result.stderr)

    def test_other_routes(self):
        for values in ["externalPulsar.enabled=true,externalPulsar.host=outside",
                       "kafka.enabled=true", "woodpecker.enabled=true",
                       "cluster.enabled=false", "pulsarv3.enabled=false"]:
            with self.subTest(values=values):
                result = render("--set", values)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("apachepulsar/pulsar:", result.stdout)
                if "outside" in values:
                    self.assertIn("address: outside", result.stdout)

    def test_offline_disabled_upgrade(self):
        result = render("--is-upgrade", "--set", "pulsar.enabled=false,pulsarv3.enabled=false")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Cannot confirm", result.stderr)

    def test_ambiguous_input(self):
        for args, error in [
            (["--set-string", "pulsarv4.enabled=true"], "must be boolean"),
            (["--set", "pulsarv3.enabled=true,pulsarv4.enabled=true"], "only one"),
            (["--set", "externalPulsar.enabled=true,pulsarv4.enabled=true"], "another MQ"),
            (["--set", "pulsar.enabled=true,pulsarv3.enabled=true"], "only one"),
            (["--set", "pulsar.enabled=true,pulsarv4.enabled=true"], "only one"),
            (["--is-upgrade", "--set", "pulsarv4.enabled=true,pulsarv4.upgrade.step=prepare,customConfigMap=other"], "chart-managed"),
            (["--is-upgrade", "--set", "externalPulsar.enabled=true,pulsarv4.enabled=true,"
              "pulsarv4.upgrade.step=prepare"], "Cannot install embedded Pulsar during upgrade"),
            (["--is-upgrade"], "Cannot confirm"),
        ]:
            result = render(*args)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)

    def test_runtime_configuration(self):
        result = render("--set", "pulsarv4.enabled=true")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('helm.sh/hook": pre-upgrade', result.stdout)
        self.assertIn('serviceName: "example-pulsarv4-broker-headless"', result.stdout)
        self.assertNotIn("org.apache.bookkeeper.stats.prometheus", result.stdout)
        self.assertIn("{ echo ruok; sleep 1; } | nc 127.0.0.1", result.stdout)
        self.assertNotIn("nc -q", result.stdout)
        self.assertEqual(result.stdout.count('echo "OK" > "${statusFilePath:-status}"'), 2)
        self.assertEqual(result.stdout.count('statusFilePath: "/pulsar/logs/status"'), 2)
        legacy = render("--set", "pulsarv3.enabled=true")
        self.assertIn("org.apache.bookkeeper.stats.prometheus", legacy.stdout)
        self.assertIn("/pulsar/status", legacy.stdout)

    def test_migration(self):
        # Replace only lookup calls in a disposable chart. Every transition
        # still runs through the real role selection and resource templates.
        with tempfile.TemporaryDirectory() as directory:
            chart = Path(directory) / "milvus"
            shutil.copytree(CHART, chart)
            helper = chart / "templates/_pulsar.tpl"
            helper.write_text(re.sub(
                r'lookup "\S+" "(\w+)" \$\.Release.Namespace (\$\w+)',
                r'index $.Values.fixture "\1" \2', helper.read_text().replace(
                    'lookup "apps/v1" "StatefulSet" $.Release.Namespace ""',
                    'dict "items" (values $.Values.fixture.StatefulSet)')))
            self.check_no_embedded(chart)
            for major in (2, 3):
                self.exercise_hops(chart, major, recovery=False)
                self.exercise_hops(chart, major, external=True)
            for major in (2, 3, 4):
                self.exercise_hops(chart, major)
                self.exercise_hops(chart, major, release="demo-pulsarv3")
                self.exercise_hops(chart, major, custom=True)

    def check_no_embedded(self, chart):
        fixture = {kind: {} for kind in ("StatefulSet", "Service", "ConfigMap")}
        for route in ("pulsar.enabled=false,pulsarv3.enabled=false",
                      "externalPulsar.enabled=true,externalPulsar.host=outside"):
            for other in (False, True):
                if other:
                    fixture["StatefulSet"]["another-broker"] = {"metadata": {
                        "labels": {"chart": "pulsarv3-4.5.0", "release": "another"},
                        "annotations": {"meta.helm.sh/release-name": "another",
                                        "meta.helm.sh/release-namespace": "default"}}}
                result = subprocess.run(
                    ["helm", "template", "example", str(chart), "--is-upgrade",
                     "--set", route, "-f", "-"], input=json.dumps({"fixture": fixture}),
                    text=True, capture_output=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("apachepulsar/pulsar:", result.stdout)
                fixture["StatefulSet"].clear()

    @staticmethod
    def objects(manifest):
        # Parse the actual Helm output, including every persistent resource.
        code = "puts JSON.generate(YAML.load_stream(STDIN.read).compact)"
        docs = json.loads(subprocess.check_output(
            ["ruby", "-ryaml", "-rjson", "-e", code], input=manifest, text=True))
        return {(d["kind"], d["metadata"]["name"]): d for d in docs
                if d["kind"] != "Job" and not (d["metadata"].get("annotations") or {}).get("helm.sh/hook")}

    def exercise_hops(self, chart, major, release="example", custom=False, recovery=True, external=False):
        layout = "pulsar" if major == 2 else f"pulsarv{major}"
        owner = {"meta.helm.sh/release-name": release,
                 "meta.helm.sh/release-namespace": "default"}
        fixture = {kind: {} for kind in ("StatefulSet", "Service", "ConfigMap", "Pod")}
        source = "apachepulsar/pulsar:" + ("2.9.5" if major == 2 else "3.0.7")
        values = {layout: {"broker": {"replicaCount": 1}, "proxy": {"replicaCount": 1},
                           "zookeeper": {"replicaCount": 1}}}
        if not recovery:
            values[layout]["components"] = {"autorecovery": False}
        if custom:
            for key in ("pulsar", "pulsarv3", "pulsarv4"):
                values.setdefault(key, {})["fullnameOverride"] = "shared-name"
        command = ["helm", "template", release, str(chart), "-f", "-"]
        switch = "pulsarv4" if major == 4 else layout
        initial = subprocess.check_output(command + ["--set", switch + ".enabled=true"],
                                          input=json.dumps(values), text=True)
        if major == 3 and not external:
            # Exercise saved explicit values as well as implicit historical defaults.
            values[layout]["enabled"] = True
        # Historical installs could own a stack while routing to external Pulsar.
        if external:
            values["externalPulsar"] = {"enabled": True, "host": "outside", "port": 6657,
                                        "tenant": "legacy", "namespace": "remote",
                                        "authPlugin": "examplePlugin", "authParams": "exampleParams"}
        objects = self.objects(initial)
        for (kind, name), obj in objects.items():
            if kind not in fixture or obj["metadata"].get("labels", {}).get("app") != layout:
                continue
            obj["metadata"].update(annotations=owner, generation=1, uid=name)
            fixture[kind][name] = obj
            if kind == "StatefulSet":
                replicas = obj["spec"]["replicas"]
                obj["status"] = {"observedGeneration": 1, "replicas": replicas,
                                 "readyReplicas": replicas, "updatedReplicas": replicas}
        self.assertEqual(len(fixture["StatefulSet"]), 5 if recovery else 4)

        def step(action, partition=0, error=None, override=None, fault=None):
            for name, obj in fixture["StatefulSet"].items():
                image = obj["spec"]["template"]["spec"]["containers"][0]["image"]
                boundary = obj["spec"]["updateStrategy"].get("rollingUpdate", {}).get("partition", 0)
                obj["status"].update(currentRevision="old", updateRevision="new")
                for i in range(obj["spec"]["replicas"]):
                    updated = i >= boundary
                    digest = "sha256:9c9947de139d4dd6c39fab55fac441ba431fc9d742eadc7833d5dcd6d1291720"
                    if updated and "@sha256:" in image:
                        digest = image.split("@")[1]
                    pod = {
                        "metadata": {"ownerReferences": [{"uid": name, "controller": True}],
                                     "labels": {"controller-revision-hash": "new" if updated else "old"}},
                        "status": {"containerStatuses": [
                            {"name": name, "ready": True, "imageID": digest}]},
                    }
                    if name.endswith("-bookie") and i == 2:
                        if fault == "revision":
                            pod["metadata"]["labels"]["controller-revision-hash"] = "old"
                        if fault == "digest":
                            pod["status"]["containerStatuses"][0]["imageID"] = "wrong"
                    fixture["Pod"][f"{name}-{i}"] = pod
            options = [*command, "--is-upgrade"]
            if override:
                options += ["--set", layout + "." + override]
            data = dict(values, fixture=fixture)
            if action:
                data[layout] = dict(values[layout], enabled=False)
                data["pulsarv4"] = {"enabled": True, "upgrade": {
                    "hop": hop, "step": action, "partition": partition}}
            result = subprocess.run(options, input=json.dumps(data), text=True, capture_output=True)
            if error:
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(error, result.stderr)
                return
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("kind: Job", result.stdout)
            if external:
                for field in ("address: outside", "port: 6657", 'tenant: "legacy"', "namespace: remote",
                              "authPlugin: examplePlugin", "authParams: exampleParams"):
                    self.assertIn(field, result.stdout)
            rendered = self.objects(result.stdout)
            self.assertEqual(set(objects), set(rendered))
            for name, obj in fixture["StatefulSet"].items():
                spec = rendered["StatefulSet", name]["spec"]
                self.assertEqual(rendered["StatefulSet", name]["metadata"]["labels"]["chart"],
                                 obj["metadata"]["labels"]["chart"])
                self.assertEqual(spec["serviceName"], obj["spec"]["serviceName"])
                image = next(c["image"] for c in spec["template"]["spec"]["containers"]
                             if c["name"] == name)
                count = spec["replicas"]
                ordinal = spec["updateStrategy"].get("rollingUpdate", {}).get("partition", 0)
                if action in (None, "prepare"):
                    self.assertEqual(image, obj["spec"]["template"]["spec"]["containers"][0]["image"])
                    expected = 0 if action and name.endswith("-recovery") else obj["spec"]["replicas"]
                    if override == "broker.replicaCount=1" and name.endswith("-broker"):
                        expected = 1
                    if name.endswith("-recovery") and (override or "").startswith("autorecovery.replicaCount="):
                        expected = int(override.split("=")[1])
                    self.assertEqual(count, expected)
                if major != 4 and name.endswith("-zookeeper"):
                    self.assertEqual(image, source)
                if action == "bookies" and name.endswith("-bookie"):
                    self.assertEqual(ordinal, partition)
                    self.assertIn(":" + hop + "@sha256:", image)
                if action == "finish" and not name.endswith("-zookeeper"):
                    self.assertIn(":4.0.15@sha256:", image)
                if action:
                    target = {"prepare": "recovery", "bookies": "bookie", "recovery": "recovery",
                              "brokers": "broker", "proxies": "proxy"}.get(action)
                    if not target or not name.endswith("-" + target):
                        self.assertEqual(spec["template"], obj["spec"]["template"], (action, name))
                annotations = rendered["StatefulSet", name]["metadata"].get("annotations") or {}
                obj["metadata"]["annotations"] = dict(owner, **annotations)
                obj["spec"] = spec
                obj["status"].update(replicas=count, readyReplicas=count,
                                     updatedReplicas=count - ordinal)

        step(None)
        step(None)
        if not recovery:
            if major == 3:
                hop = "4.0.15"
                step("prepare", error="Migration requires AutoRecovery")
            step(None, error="incomplete Pulsar layout", override="components.autorecovery=true")
            return
        step(None, override="autorecovery.replicaCount=2")
        step(None, override="autorecovery.replicaCount=1")
        step(None, error="Cannot remove", override="components.autorecovery=false")
        step(None, error="Cannot remove", override="components.broker=false")
        if release != "example":
            return
        for route in ("pulsar.enabled=false,pulsarv3.enabled=false",
                      "externalPulsar.enabled=true,externalPulsar.host=outside"):
            # An explicit embedded selection with a changed name fails before the
            # ownership fallback used by implicit or disabled layouts.
            explicit = values[layout].get("enabled") and route.startswith("externalPulsar")
            message = "Cannot install embedded Pulsar" if explicit else "Cannot discard"
            step(None, error=message, override="fullnameOverride=changed," + route)
            step(None, override="broker.replicaCount=1," + route)
        if custom:
            return
        for component in ("broker", "proxy", "bookkeeper", "zookeeper", "autorecovery"):
            step(None, error="positive replica", override=component + ".replicaCount=0")
        # Older charts could already have left a broker at zero.
        broker = next(obj for name, obj in fixture["StatefulSet"].items() if name.endswith("-broker"))
        broker["spec"]["replicas"] = 0
        broker["status"].update(replicas=0, readyReplicas=0, updatedReplicas=0)
        step(None, override="broker.replicaCount=1")
        step(None)
        if major != 3:
            return
        hop = "4.0.15"
        step("finish", error="Finish requires")
        step("bookies", 2, "autorecovery")
        for override, message in [
                ("images.broker.tag=4.0.15", "Conflicting migration image"),
                ("images.proxy.repository=other", "Conflicting migration image"),
                ("components.broker=false", "Cannot remove"),
                ("broker.replicaCount=2", "Cannot change replicas"),
                ("bookkeeper.volumes.journal.size=9Gi", "Cannot change storage")]:
            step("prepare", error=message, override=override)
        step("prepare")
        step("bookies", 2, "Cannot change replicas", "autorecovery.replicaCount=2")
        step("bookies", 0, "partition")
        for role in ("broker", "zookeeper"):
            step("bookies", 2, "settings changed", f"{role}.resources.requests.cpu=700m")
            step("bookies", 2)
        step("recovery", error="Complete bookie")
        for fault in ("revision", "digest"):
            step("bookies", 1, "Verify owner", fault=fault)
        bookie = next(obj for name, obj in fixture["StatefulSet"].items() if name.endswith("-bookie"))
        bookie["status"]["readyReplicas"] -= 1
        step("bookies", 1, "Wait for")
        bookie["status"]["readyReplicas"] += 1
        step("bookies", 1)
        step("bookies", 0)
        step("recovery")
        step("brokers")
        step("proxies")
        step("finish")
        hop = "auto"
        step("hold")
        values[layout]["enabled"] = False
        values["pulsarv4"] = {"enabled": True, "upgrade": {"hop": "auto", "step": "hold", "partition": 0}}
        step(None)
        step(None)


if __name__ == "__main__":
    unittest.main()
