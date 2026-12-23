"""Render the Milvus chart with Helm and check the embedded MQ selection."""
import subprocess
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

    def test_ambiguous_input(self):
        for args, error in [
            (["--set-string", "pulsarv4.enabled=true"], "must be boolean"),
            (["--set", "pulsarv3.enabled=true,pulsarv4.enabled=true"], "only one"),
            (["--set", "externalPulsar.enabled=true,pulsarv4.enabled=true"], "another MQ"),
            (["--is-upgrade"], "Cannot confirm"),
        ]:
            result = render(*args)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)


if __name__ == "__main__":
    unittest.main()
