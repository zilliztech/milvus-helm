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
            ("", "4.0.15@sha256:", "pulsarv3"),
            ("pulsar.enabled=false", "4.0.15@sha256:", "pulsarv3"),
            ("pulsar.enabled=false,pulsarv3.enabled=false,pulsarv4.enabled=true",
             "4.0.15@sha256:", "pulsarv3"),
            ("pulsarv3.enabled=true", "3.0.7", "pulsarv3"),
            ("pulsar.enabled=true,pulsarv3.enabled=false", "2.9.5", "pulsar"),
        ]:
            with self.subTest(values=values):
                result = render("--set", values) if values else render()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"address: example-{layout}-proxy", result.stdout)
                images = [line for line in result.stdout.splitlines()
                          if "image:" in line and "apachepulsar/" in line]
                self.assertGreaterEqual(len(images), 5)
                for image in images:
                    self.assertIn("apachepulsar/pulsar:" + tag, image)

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

    def test_disabled_upgrade(self):
        result = render("--is-upgrade", "--set", "pulsar.enabled=false,pulsarv3.enabled=false")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("apachepulsar/pulsar:", result.stdout)

    def test_ambiguous_input(self):
        for args, error in [
            (["--set-string", "pulsarv4.enabled=true"], "must be boolean"),
            (["--set", "pulsarv3.enabled=true,pulsarv4.enabled=true"], "only one"),
            (["--set", "externalPulsar.enabled=true,pulsarv4.enabled=true"], "another MQ"),
            (["--set", "pulsar.enabled=true,pulsarv3.enabled=true"], "only one"),
            (["--set", "pulsar.enabled=true,pulsarv4.enabled=true"], "only one"),
            (["--is-upgrade", "--set", "pulsarv4.enabled=true,pulsarv4.upgrade.step=prepare,customConfigMap=other"], "chart-managed"),
            (["--is-upgrade"], "Cannot confirm"),
        ]:
            result = render(*args)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)

    def test_runtime_configuration(self):
        result = render("--set", "pulsarv4.enabled=true")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("org.apache.pulsar.metrics.prometheus.bookkeeper.PrometheusMetricsProvider",
                      result.stdout)
        self.assertNotIn("org.apache.bookkeeper.stats.prometheus", result.stdout)
        self.assertIn("{ echo ruok; sleep 1; } | nc 127.0.0.1", result.stdout)
        self.assertNotIn("nc -q", result.stdout)
        self.assertEqual(result.stdout.count('echo "OK" > "${statusFilePath:-status}"'), 2)
        self.assertEqual(result.stdout.count('statusFilePath: "/pulsar/logs/status"'), 2)
        legacy = render("--set", "pulsarv3.enabled=true")
        self.assertIn("org.apache.bookkeeper.stats.prometheus", legacy.stdout)
        self.assertIn("/pulsar/logs/status", legacy.stdout)

    def test_migration(self):
        # Replace only lookup calls in a disposable chart. Every transition
        # still runs through the real role selection and resource templates.
        with tempfile.TemporaryDirectory() as directory:
            chart = Path(directory) / "milvus"
            shutil.copytree(CHART, chart)
            helper = chart / "templates/_pulsar.tpl"
            helper.write_text(re.sub(
                r'lookup "\S+" "(\w+)" \$\.Release.Namespace (\$\w+)',
                r'index $.Values.fixture "\1" \2', helper.read_text()))
            for major in (2, 3):
                self.exercise_hops(chart, major)

    def exercise_hops(self, chart, major):
        layout = "pulsar" if major == 2 else "pulsarv3"
        stem = "example-" + layout + "-"
        owner = {"meta.helm.sh/release-name": "example",
                 "meta.helm.sh/release-namespace": "default"}
        fixture = {kind: {} for kind in ("StatefulSet", "Service", "ConfigMap", "Pod")}
        source = "apachepulsar/pulsar:" + ("2.9.5" if major == 2 else "3.0.7")
        for role in ("broker", "proxy", "bookie", "recovery", "zookeeper"):
            name = stem + role
            replicas = 3 if role == "bookie" else 1
            for kind in fixture:
                fixture[kind][name] = {"metadata": {"annotations": owner, "generation": 1, "uid": name}}
            fixture["StatefulSet"][name].update({
                "spec": {"replicas": replicas, "serviceName": name, "template": {"spec": {
                    "containers": [{"name": name, "image": source}]}}},
                "status": {"observedGeneration": 1, "replicas": replicas,
                           "readyReplicas": replicas, "updatedReplicas": replicas},
            })

        def step(action, partition=0, error=None):
            for name, obj in fixture["StatefulSet"].items():
                image = obj["spec"]["template"]["spec"]["containers"][0]["image"]
                digest = ("9bcbad78a65a09b3fe5d3acd158574ad0eda4531cc8c49db16760a2ed1364070"
                          if ":2." in image else "9c9947de139d4dd6c39fab55fac441ba431fc9d742eadc7833d5dcd6d1291720")
                for i in range(obj["spec"]["replicas"]):
                    fixture["Pod"][f"{name}-{i}"] = {
                        "metadata": {"ownerReferences": [{"uid": name}]},
                        "status": {"containerStatuses": [
                            {"name": name, "ready": True, "imageID": "sha256:" + digest}]},
                    }
            result = subprocess.run(
                ["helm", "template", "example", str(chart), "--is-upgrade", "-f", "-"],
                input=json.dumps({
                    "fixture": fixture,
                    layout: {"broker": {"replicaCount": 1}, "proxy": {"replicaCount": 1},
                             "zookeeper": {"replicaCount": 1}},
                    "pulsarv4": {"enabled": True, "upgrade": {
                        "hop": hop, "step": action, "partition": partition}},
                }), text=True, capture_output=True)
            if error:
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(error, result.stderr)
                return
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("kind: Job", result.stdout)
            for name, obj in fixture["StatefulSet"].items():
                doc = next(d for d in result.stdout.split("\n---")
                           if 'kind: StatefulSet' in d and f'  name: "{name}"\n' in d)
                image = re.search(r'\n      - name: "' + name + r'"\s+image: "([^"]+)"', doc)[1]
                count = int(re.search(r'\n  replicas: (\d+)', doc)[1])
                part = re.search(r'\n      partition: (\d+)', doc)
                ordinal = int(part[1]) if part else 0
                if name.endswith("-zookeeper"):
                    self.assertEqual(image, source)
                if action == "bookies" and name.endswith("-bookie"):
                    self.assertEqual(ordinal, partition)
                    self.assertIn(":" + hop + "@sha256:", image)
                if action == "finish" and not name.endswith("-zookeeper"):
                    self.assertIn(":4.0.15@sha256:", image)
                obj["spec"]["template"]["spec"]["containers"][0]["image"] = image
                obj["spec"]["replicas"] = count
                obj["spec"]["updateStrategy"] = {"rollingUpdate": {"partition": ordinal}}
                obj["status"].update(replicas=count, readyReplicas=count,
                                     updatedReplicas=count - ordinal)

        for hop in (["3.0.7", "4.0.15"] if major == 2 else ["4.0.15"]):
            step("finish", error="Finish requires")
            step("bookies", 2, "autorecovery")
            step("prepare")
            step("bookies", 0, "partition")
            step("bookies", 2)
            step("bookies", 2)
            step("recovery", error="Complete bookie")
            step("bookies", 1)
            step("bookies", 0)
            step("recovery")
            step("brokers")
            step("proxies")
        step("finish")
        hop = "auto"
        step("hold")


if __name__ == "__main__":
    unittest.main()
