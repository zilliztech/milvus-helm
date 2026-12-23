"""Regenerate the local Pulsar dependencies from the pinned Milvus release."""
from pathlib import Path
import argparse
import io
import re
import subprocess
import tarfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--sources-only", action="store_true", help="Prepare local file dependencies without changing tracked archives")
args = parser.parse_args()

root = Path(__file__).resolve().parents[1]
base = "85bb4b4a19cb5b67d8af8350a100b7f45c670c17"
for package, alias in [("pulsarv2-2.7.8", "pulsar"), ("pulsar-3.3.0", "pulsarv3")]:
    path = f"charts/milvus/charts/{package}.tgz"
    original = subprocess.check_output(["git", "show", f"{base}:{path}"], cwd=root)
    prefix = "embedded." + alias
    entries = []
    with tarfile.open(fileobj=io.BytesIO(original)) as archive:
        for member in archive:
            if not member.isfile():
                continue
            name, rel = member.name.split("/", 1)
            dest = root / "vendor" / name / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            data = archive.extractfile(member).read()
            if rel.startswith("templates/"):
                text = re.sub(r'((?:define|include|template)\s+")pulsar\.', rf'\1{prefix}.', data.decode())
                text = text.replace('(print $.Template.BasePath "/', '("' + prefix + '/')
                if not dest.name.startswith("_"):
                    key = prefix + "/" + rel[len("templates/"):]
                    entries.append(key)
                    text = '{{ define "' + key + '" }}' + text + '{{ end }}'
                data = text.encode()
            dest.write_bytes(data)
    index = root / "vendor" / name / "templates/_render.tpl"
    index.write_text('{{ define "' + prefix + '.render" }}\n' +
                     ''.join('---\n{{ include "' + key + '" . }}\n' for key in sorted(entries)) +
                     '{{ end }}\n')
    if not args.sources_only:
        subprocess.run(["helm", "package", root / "vendor" / name, "-d", root / path.rsplit("/",1)[0]], check=True)
