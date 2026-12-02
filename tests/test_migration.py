import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "brew2port.sh"


class MigrationTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.out = self.root / "out"
        self.calls = self.root / "calls"
        self.calls.touch()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env = {
            "PATH": f"{self.bin}{os.pathsep}/usr/bin:/bin",
            "HOME": directory.name,
            "CALLS": str(self.calls),
        }
        self.mock("brew", r"""
printf 'brew %s\n' "$*" >> "$CALLS"
case "$1 $2" in
  'list --formula')
    printf 'git 1.0\nwget 1.0\n'
    [ "${FORMULA_FAIL:-0}" = 0 ] ;;
  'list --cask') exit 0 ;;
  'bundle dump')
    [ "${BUNDLE_OK:-0}" = 1 ] || exit 1
    printf 'brew "git"\nbrew "wget"\n' > "${4#--file=}" ;;
  'leaves --installed-on-request') printf 'git\nwget\n' ;;
  'uninstall wget'|'uninstall git') exit 0 ;;
  *) exit 2 ;;
esac
""")
        self.mock("port", 'case "$*" in "-q info --name "*) exit 0 ;; *) exit 1 ;; esac\n')
        self.mock("sudo", r"""
printf 'sudo %s\n' "$*" >> "$CALLS"
case "$*" in
  '-v'|'port -N selfupdate'|'port -N install wget') exit 0 ;;
  'port -N install git') [ "${INSTALL_FAIL:-0}" = 0 ] ;;
  *) exit 2 ;;
esac
""")

    def mock(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\n" + body)
        path.chmod(0o755)

    def migrate(self, **env):
        return subprocess.run(
            ["/bin/bash", str(SCRIPT), "--no-banner", "--out", str(self.out),
             "--apply", "--uninstall-brew", "--yes", "--formula", "git", "--formula", "wget"],
            env=self.env | env, capture_output=True, text=True, timeout=15,
        )

    def test_stops_removal_when_both_backups_fail(self):
        result = self.migrate(FORMULA_FAIL="1")
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("requires a successful formula backup or Brewfile", result.stdout)
        self.assertNotIn("sudo ", self.calls.read_text())
        self.assertNotIn("brew uninstall", self.calls.read_text())

    def test_successful_brewfile_allows_removal(self):
        result = self.migrate(FORMULA_FAIL="1", BUNDLE_OK="1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("brew uninstall git", self.calls.read_text())

    def test_partial_migration_preserves_failed_formula_and_returns_error(self):
        result = self.migrate(INSTALL_FAIL="1")
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertNotIn("brew uninstall git", self.calls.read_text())
        self.assertIn("brew uninstall wget", self.calls.read_text())
        self.assertIn("git\tgit\tFAILED\tkept", (self.out / "results.tsv").read_text())
        self.assertIn("Failed            : 1", (self.out / "summary.txt").read_text())


if __name__ == "__main__":
    unittest.main()
