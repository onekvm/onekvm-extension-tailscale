"""Exercise the updater on a copy of both OpenEmbedded recipes."""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.script = root / "scripts/check-tailscale-version.py"
        self.script.parent.mkdir()
        shutil.copy(ROOT / "scripts" / self.script.name, self.script)
        shutil.copytree(ROOT / "oe-recipes", root / "oe-recipes")
        self.client = root / "oe-recipes/recipes-connectivity/tailscale"
        self.extension = root / "oe-recipes/recipes-onekvm/tailscale"
        self.version = next(self.client.glob("tailscale_*.bb")).stem.removeprefix("tailscale_")
        major, minor, patch = self.version.split(".")
        self.next_version = f"{major}.{minor}.{int(patch) + 1}"

    def run_update(self, version, *args):
        return subprocess.run(
            [sys.executable, self.script, *args],
            env={**os.environ, "TAILSCALE_VERSION": version, "TAILSCALE_SRCREV": "a" * 40, "GITHUB_OUTPUT": ""},
            capture_output=True, text=True,
        )

    def test_upgrade_and_recheck(self):
        for args in (["--update"], [], ["--update"]):
            result = self.run_update("v" + self.next_version, *args)
            self.assertEqual(result.returncode, 0, result.stderr)
        client = self.client / f"tailscale_{self.next_version}.bb"
        extension = self.extension / f"onekvm-extension-tailscale_{self.next_version}.bb"
        self.assertEqual(list(self.client.glob("*.bb")), [client])
        self.assertEqual(list(self.extension.glob("*.bb")), [extension])
        self.assertIn('SRCREV = "' + "a" * 40 + '"', client.read_text())
        self.assertIn(f"tailscale (>= {self.next_version}-r0.onekvm1)", extension.read_text())

    def test_refuse_ambiguous_client(self):
        (self.client / f"tailscale_{self.next_version}.bb").touch()
        result = self.run_update(self.next_version, "--update")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("expected one Tailscale client recipe", result.stderr)
        self.assertTrue((self.extension / f"onekvm-extension-tailscale_{self.version}.bb").exists())
