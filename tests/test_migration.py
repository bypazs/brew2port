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
        self.mock("port", r"""
case "$*" in
  "-q info --name "*|'diagnose --quiet') exit 0 ;;
  '-q outdated')
    if [ "${OUTDATED_FAIL:-0}" = 1 ] || [ -f "$CALLS.upgrade-attempted" ]; then
      echo 'simulated registry error' >&2
      exit 1
    fi
    if [ "${OUTDATED_PORTS:-0}" = 1 ]; then
      echo 'git 1.0 < 2.0'
    fi ;;
  'version') echo 'Version: 2.12.7' ;;
  '-q installed active') echo 'git @1.0 (active)' ;;
  *) exit 1 ;;
esac
""")
        self.mock("sudo", r"""
printf 'sudo %s\n' "$*" >> "$CALLS"
case "$*" in
  '-v'|'port -N selfupdate'|'port -N install wget') exit 0 ;;
  'port -N install git') [ "${INSTALL_FAIL:-0}" = 0 ] ;;
  'port -N upgrade outdated') touch "$CALLS.upgrade-attempted"; exit 1 ;;
  *) exit 2 ;;
esac
""")

    def mock(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\n" + body)
        path.chmod(0o755)

    def run_cli(self, *args, **env):
        return subprocess.run(
            ["/bin/bash", str(SCRIPT), "--no-banner", "--out", str(self.out), *args],
            env=self.env | env, capture_output=True, text=True, timeout=15,
        )

    def migrate(self, **env):
        return self.run_cli("--apply", "--uninstall-brew", "--yes",
                            "--formula", "git", "--formula", "wget", **env)

    def run_folders(self):
        return set(self.out.glob("run-*"))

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
        folder, = self.run_folders()
        self.assertIn("git\tgit\tFAILED\tkept", (folder / "results.tsv").read_text())
        self.assertIn("Failed            : 1", (folder / "summary.txt").read_text())

    def test_reused_output_directory_preserves_previous_run(self):
        self.mock("date", "echo 20261202-120000\n")
        self.out.mkdir()
        legacy = self.out / "brew-formulae.txt"
        legacy.write_text("legacy 1.0\n")
        first = self.migrate(BUNDLE_OK="1")
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        first_dir, = self.run_folders()
        filenames = ("brew-formulae.txt", "Brewfile", "brew2port.log", "summary.txt")
        backups = {name: (first_dir / name).read_bytes() for name in filenames}

        second = self.migrate(FORMULA_FAIL="1")
        self.assertEqual(second.returncode, 1, second.stdout + second.stderr)
        self.assertEqual(len(self.run_folders()), 2)
        self.assertEqual(legacy.read_text(), "legacy 1.0\n")
        for name, contents in backups.items():
            self.assertEqual((first_dir / name).read_bytes(), contents)

    def test_checkup_reports_unknown_when_outdated_check_fails(self):
        result = self.run_cli("--checkup", "--yes", OUTDATED_FAIL="1")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Couldn't check for outdated ports", result.stdout)
        self.assertNotIn("Everything is up to date", result.stdout)
        self.assertNotIn("port -N upgrade outdated", self.calls.read_text())
        folder, = self.run_folders()
        self.assertRegex((folder / "summary.txt").read_text(), r"Still outdated\s+unknown")
        self.assertIn("simulated registry error", (folder / "brew2port.log").read_text())

    def test_checkup_reports_zero_after_successful_empty_result(self):
        result = self.run_cli("--checkup", "--yes")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Everything is up to date", result.stdout)
        folder, = self.run_folders()
        self.assertRegex((folder / "summary.txt").read_text(), r"Still outdated\s+0")

    def test_checkup_reports_unknown_when_upgrade_and_recheck_fail(self):
        result = self.run_cli("--checkup", "--yes", OUTDATED_PORTS="1")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Some upgrades failed", result.stdout)
        self.assertIn("Couldn't recheck for outdated ports", result.stdout)
        folder, = self.run_folders()
        self.assertRegex((folder / "summary.txt").read_text(), r"Still outdated\s+unknown")


if __name__ == "__main__":
    unittest.main()
