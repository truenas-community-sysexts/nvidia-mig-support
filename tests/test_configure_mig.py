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


class EnsureDockerRunning(unittest.TestCase):
    """STATE holds docker's state; docker.state.start_service sets it."""

    def outcome(self, first, after_start="up", drop_after=None):
        script = f"""
STATE=$(mktemp); N=$(mktemp); CALLS=$(mktemp); echo {first} > "$STATE"; echo 0 > "$N"
trap 'rm -f "$STATE" "$N" "$CALLS"' EXIT
midclt() {{
    if [ "$2" = docker.state.start_service ]; then echo START >> "$CALLS"; echo {after_start} > "$STATE"; return; fi
    echo $(( $(cat "$N") + 1 )) > "$N"
    [ "$(cat "$N")" != "{drop_after}" ] || echo failed > "$STATE"
    if [ "$(cat "$STATE")" = up ]; then echo '{{"status": "RUNNING"}}'; else echo '{{"status": "FAILED"}}'; fi
}}
systemctl() {{
    case "$1" in
        is-active) [ "$(cat "$STATE")" = up ] ;;
        is-failed) [ "$(cat "$STATE")" = failed ] ;;
        reset-failed) echo RESET >> "$CALLS" ;;
    esac
}}
""" + function_source("ensure_docker_running") + """
DOCKER_POLL=0
if ensure_docker_running >/dev/null; then echo ok; else echo down; fi
cat "$CALLS"
"""
        p = subprocess.run(["bash", "-c", "set -euo pipefail\n" + script],
                           capture_output=True, text=True, check=True)
        state, *calls = p.stdout.split()
        return state, calls

    def test_running_docker_is_left_alone(self):
        self.assertEqual(self.outcome("up"), ("ok", []))

    def test_refused_start_is_recovered(self):
        self.assertEqual(self.outcome("failed"), ("ok", ["RESET", "START"]))

    def test_docker_that_drops_after_looking_up_is_recovered(self):
        # What happened on hardware: up briefly, then the restart was refused.
        self.assertEqual(self.outcome("up", drop_after=3), ("ok", ["RESET", "START"]))

    def test_docker_that_never_starts_is_reported(self):
        state, calls = self.outcome("failed", after_start="failed")
        self.assertEqual((state, calls.count("START")), ("down", 3))


class Contract(unittest.TestCase):
    def test_no_catalog_assignment_before_the_version_gate_exits(self):
        self.assertLess(TEXT.index("! $CATALOG_MIG ||"), TEXT.index(
            'run_with_elapsed_capture "    Applying GPU config" app_update'))

    def test_boot_script_never_calls_middleware(self):
        self.assertNotIn("midclt", SETUP.read_text())


if __name__ == "__main__":
    unittest.main()
