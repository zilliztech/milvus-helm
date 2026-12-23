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
base = "85bb4b4a19cb5b67d8af8350a100b7f45c670c17"

def upstream(package):
    if package == "pulsarv2-2.7.8":
        return subprocess.check_output(
            ["git", "show", f"{base}:charts/milvus/charts/{package}.tgz"], cwd=root)
    url = "https://archive.apache.org/dist/pulsar/helm-chart/4.5.0/pulsar-4.5.0.tgz"
    with urllib.request.urlopen(url, timeout=90) as response:
        archive = response.read()
    if hashlib.sha256(archive).hexdigest() != "f9d7c0fb7e04499071934d6cf3fc76229b8b1e8295bf982b4e2dfa93f947934a":
        raise ValueError("Unexpected Pulsar chart digest")
    return archive


for package, alias in [("pulsarv2-2.7.8", "pulsar"), ("pulsar-4.5.0", "pulsarv3")]:
    path = root / "charts/milvus/charts" / (package + ".tgz")
    # CI builds local dependencies from the checked-in packages, offline.
    original = path.read_bytes() if args.sources_only else upstream(package)
    prefix = "embedded." + alias
    entries = []
    with tarfile.open(fileobj=io.BytesIO(original)) as archive:
        for member in archive:
            if not member.isfile() or member.name.endswith("/templates/NOTES.txt") and member.name.count("/") == 2:
                continue
            name, rel = member.name.split("/", 1)
            if name != package.rsplit("-", 1)[0] or ".." in Path(rel).parts or Path(rel).is_absolute():
                raise ValueError("Invalid dependency path")
            dest = root / "vendor" / package / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            data = archive.extractfile(member).read()
            if not args.sources_only and rel.startswith("templates/"):
                text = re.sub(r'((?:define|include|template)\s+")pulsar\.', rf'\1{prefix}.', data.decode())
                text = text.replace('(print $.Template.BasePath "/', '("' + prefix + '/')
                role = dest.name.split("-")[0]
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
            dest.write_bytes(data)
    if not args.sources_only:
        source = root / "vendor" / package
        index = source / "templates/_render.tpl"
        index.write_text('{{ define "' + prefix + '.render" }}\n' +
                         ''.join('---\n{{ include "' + key + '" . }}\n' for key in sorted(entries)) +
                         '{{ end }}\n')
        subprocess.run(["helm", "package", source, "-d", path.parent], check=True)
