"""configure-mig: which TrueNAS versions can assign a MIG device to a catalog
app, the custom-app help, and restarting the apps it stopped."""
import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CONFIGURE = ROOT / "scripts" / "configure-mig.sh"
SETUP = ROOT / "sysext" / "usr" / "bin" / "nvidia-mig-setup"
TEXT = CONFIGURE.read_text()


def function_source(name):
    return re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", TEXT, re.M | re.S).group(0)


def run(script, *args):
    return subprocess.run(["bash", "-c", "set -euo pipefail\n" + script, "bash", *args],
                          capture_output=True, text=True, check=True).stdout


class CatalogAppSupport(unittest.TestCase):
    def keeps(self, version):
        return run(function_source("catalog_apps_keep_mig_uuid")
                   + 'if catalog_apps_keep_mig_uuid "$1"; then echo yes; else echo no; fi\n',
                   version).strip() == "yes"

    def test_versions_that_keep_the_uuid(self):
        for v in ("25.10.0", "25.10.3.1", "25.10.7", "25.04.2.6", "26.0.0-BETA.3"):
            self.assertTrue(self.keeps(v), v)

    def test_versions_that_replace_the_uuid(self):
        for v in ("25.10.8", "25.10.9", "25.10.10", "25.10.8.1",
                  "27.0.0-RC.1", "27.0.0", "27.0.1", "27.1.0", "28.0.0-BETA.1"):
            self.assertFalse(self.keeps(v), v)

    def test_unreadable_version_uses_the_custom_app_route(self):
        for v in ("", "unknown", "master-20261221"):
            self.assertFalse(self.keeps(v), v)


class CustomAppHelp(unittest.TestCase):
    def test_names_the_device_twice(self):
        out = run(function_source("print_custom_app_help") + 'print_custom_app_help "$1"\n', "MIG-abc")
        self.assertIn("CUDA_VISIBLE_DEVICES: MIG-abc", out)
        self.assertIn('device_ids: ["MIG-abc"]', out)


class RestartStoppedApps(unittest.TestCase):
    def started(self, stopped, skip=()):
        out = run('run_with_elapsed_capture() { shift; ELAPSED=1; CAPTURED_OUT=""; echo "CALL $*"; }\n'
                  + function_source("restart_stopped_apps")
                  + f"STOPPED_APPS=({' '.join(stopped)})\n" + 'restart_stopped_apps "$@"\n'
                  + 'restart_stopped_apps\n', *skip)
        return re.findall(r"^CALL midclt call -j app\.start (\S+)$", out, re.M)

    def test_starts_each_stopped_app_once(self):
        self.assertEqual(self.started(["a", "b"]), ["a", "b"])

    def test_skips_apps_the_assignment_loop_restarts(self):
        self.assertEqual(self.started(["a", "b"], ["b"]), ["a"])

    def test_nothing_stopped(self):
        self.assertEqual(self.started([]), [])


class Contract(unittest.TestCase):
    def test_no_catalog_assignment_before_the_version_gate_exits(self):
        self.assertLess(TEXT.index("! $CATALOG_MIG ||"), TEXT.index("midclt call -j app.update"))

    def test_boot_script_never_calls_middleware(self):
        self.assertNotIn("midclt", SETUP.read_text())


if __name__ == "__main__":
    unittest.main()
