"""Regenerate the local Pulsar dependencies from pinned releases."""
from pathlib import Path
import argparse
import hashlib
import urllib.request
import io
import re
import subprocess
import tarfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--sources-only", action="store_true", help="Prepare local file dependencies without changing tracked archives")
args = parser.parse_args()

root = Path(__file__).resolve().parents[1]
chart = root / "charts/milvus"
legacy_digests = {
    "pulsarv2-2.7.8": "bca455b2a49ce5443910514ff0f7b130e3468de0d17c61d5763ed56047714915",
    "pulsar-3.3.0": "2c0bcd415403d55f2cd941d543b9801e6daed99998b23d7dd4f18bce5a6a89e2",
}


def generated(path, text):
    content = "\n".join(line.rstrip() for line in text.rstrip().splitlines()) + "\n"
    if args.sources_only:
        if path.read_text() != content:
            raise ValueError(f"Regenerate {path.name} with scripts/vendor-pulsar.py")
    else:
        path.write_text(content)



def upstream():
    url = "https://archive.apache.org/dist/pulsar/helm-chart/4.8.0/pulsar-4.8.0.tgz"
    with urllib.request.urlopen(url, timeout=90) as response:
        archive = response.read()
    if hashlib.sha256(archive).hexdigest() != "464f4a268463d187c9bc83b365b31de0b4a460533d948a04f846ba9b026068f5":
        raise ValueError("Unexpected Pulsar chart digest")
    return archive


for package, alias in [("pulsarv2-2.7.8", "pulsar"), ("pulsar-3.3.0", "pulsarv3"), ("pulsarv4-4.8.0", "pulsarv4")]:
    path = root / "charts/milvus/charts" / (package + ".tgz")
    # CI builds local dependencies from the checked-in packages, offline.
    legacy = alias != "pulsarv4"
    original = path.read_bytes() if legacy or args.sources_only else upstream()
    if legacy and hashlib.sha256(original).hexdigest() != legacy_digests[package]:
        raise ValueError(f"Unexpected original package digest for {package}")
    source = root / "vendor" / package
    templates = []
    prefix = "embedded." + alias
    entries = []
    with tarfile.open(fileobj=io.BytesIO(original)) as archive:
        for member in archive:
            if not member.isfile() or member.name.endswith("/templates/NOTES.txt") and member.name.count("/") == 2:
                continue
            name, rel = member.name.split("/", 1)
            if name not in ("pulsar", "pulsarv2", "pulsarv4") or ".." in Path(rel).parts or Path(rel).is_absolute():
                raise ValueError("Invalid dependency path")
            dest = root / "vendor" / package / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            data = archive.extractfile(member).read()
            if legacy:
                dest.write_bytes(data)
            elif rel == "Chart.yaml":
                data = data.replace(b"\nname: pulsar\n", b"\nname: pulsarv4\n")
            if (legacy or not args.sources_only) and rel.startswith("templates/"):
                text = re.sub(r'((?:define|include|template)\s+")pulsar\.', rf'\1{prefix}.', data.decode())
                text = re.sub(r'((?:define|include|template)\s+")(common\.|oxia[.-]|dekaf\.)',
                              rf'\1{prefix}.\2', text)
                text = text.replace('(print $.Template.BasePath "/', '("' + prefix + '/')
                role = dest.name.split("-")[0]
                if legacy and dest.name == "broker-statefulset.yaml":
                    text = text.replace('kind: StatefulSet\nmetadata:\n', 'kind: StatefulSet\nmetadata:\n  annotations:\n    milvus.io/pulsar-settings: {{ .settingsHash | quote }}\n', 1)
                if role in ("broker", "proxy"):
                    text = text.replace(
                        'echo "OK" > status',
                        'echo "OK" > {{ if .Values.milvusV4.' + role + ' }}"/pulsar/logs/status"{{ else }}status{{ end }}',
                    ).replace(
                        '. }}/status"', '. }}/{{ if .Values.milvusV4.' + role + ' }}logs/{{ end }}status"',
                    )
                    if dest.name.endswith("-statefulset.yaml"):
                        text = text.replace("    type: RollingUpdate", """    type: RollingUpdate
{{- with .Values.%s.migrationPartition }}
    rollingUpdate:
      partition: {{ . }}
{{- end }}""" % role)
                if alias == "pulsar" and dest.name == "bookkeeper-statefulset.yaml":
                    # Reconcile old root-owned data before starting the non-root image.
                    text = text.replace("    spec:\n", """    spec:
      {{- if .Values.milvusLegacyBookieUpgrade }}
      securityContext:
        fsGroup: 0
        fsGroupChangePolicy: Always
      {{- end }}
""", 1)
                text = text.replace(
                    'org.apache.bookkeeper.stats.prometheus.PrometheusMetricsProvider',
                    '{{ if .Values.milvusV4.bookie }}org.apache.pulsar.metrics.prometheus.bookkeeper.PrometheusMetricsProvider{{ else }}org.apache.bookkeeper.stats.prometheus.PrometheusMetricsProvider{{ end }}',
                )
                if not dest.name.startswith("_"):
                    key = prefix + "/" + rel[len("templates/"):]
                    entries.append(key)
                    text = '{{ define "' + key + '" }}' + text + '{{ end }}'
                data = text.encode()
                if legacy:
                    templates.append(text)
            if not legacy:
                dest.write_bytes(data)
    if legacy or not args.sources_only:
        render = ('{{ define "' + prefix + '.render" }}\n' +
                  ''.join('---\n{{ include "' + key + '" . }}\n' for key in sorted(entries)) +
                  '{{ end }}\n')
        if legacy:
            # The historical tarballs must stay byte-identical. Helm evaluates
            # dependency conditions before lookup, so compile named templates
            # from those packages for deferred, release-aware rendering.
            dest = chart / "templates" / ("_" + alias + "_generated.tpl")
            generated(dest, "{{/* Generated by scripts/vendor-pulsar.py from " + package +
                            ".tgz. Do not edit. */}}\n" + "\n".join(templates) + "\n" + render)
            generated(chart / (alias + "-defaults.yaml"), (source / "values.yaml").read_text())
        else:
            (source / "templates/_render.tpl").write_text(render)
            subprocess.run(["helm", "package", source, "-d", path.parent], check=True)
