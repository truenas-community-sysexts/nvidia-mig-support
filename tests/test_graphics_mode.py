"""Tests for gpu_in_graphics_mode, run against a fake sysfs and nvidia-smi.

install-mig-sysext.sh and configure-mig.sh each carry a verbatim copy (both
are self-contained scripts); the function is extracted and run under bash."""
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = [ROOT / "scripts" / n for n in ("install-mig-sysext.sh", "configure-mig.sh")]

NVIDIA, INTEL = "0x10de", "0x8086"
VGA, COMPUTE_3D, AUDIO = "0x030000", "0x030200", "0x040300"


def function_source(path):
    return re.search(r"^gpu_in_graphics_mode\(\) \{\n.*?^\}\n", path.read_text(), re.M | re.S).group(0)


def warns(devices, mig_modes=("Disabled",), smi_works=True):
    with tempfile.TemporaryDirectory() as tmp:
        sysfs = Path(tmp) / "devices"
        sysfs.mkdir()
        for i, (vendor, cls) in enumerate(devices):
            dev = sysfs / f"0000:{i:02x}:00.0"
            dev.mkdir()
            (dev / "vendor").write_text(vendor + "\n")
            (dev / "class").write_text(cls + "\n")
        smi = Path(tmp) / "nvidia-smi"
        body = "".join(f"echo '{m}'\n" for m in mig_modes) if smi_works else "exit 9\n"
        smi.write_text("#!/bin/sh\n" + body)
        smi.chmod(0o755)
        script = ("set -euo pipefail\n" + function_source(SCRIPTS[0])
                  + 'if gpu_in_graphics_mode "$1" "$2"; then echo warn; else echo quiet; fi\n')
        p = subprocess.run(["bash", "-c", script, "bash", str(sysfs), str(smi)],
                           capture_output=True, text=True, check=True)
        return p.stdout.strip() == "warn"


class GraphicsMode(unittest.TestCase):
    def test_copies_match(self):
        self.assertEqual(function_source(SCRIPTS[0]), function_source(SCRIPTS[1]))

    def test_vga_card_without_mig_warns(self):
        self.assertTrue(warns([(NVIDIA, VGA), (NVIDIA, AUDIO)]))
        self.assertTrue(warns([(NVIDIA, VGA)], ["[N/A]"]))

    def test_vga_card_warns_when_nvidia_smi_fails(self):
        self.assertTrue(warns([(NVIDIA, VGA)], smi_works=False))

    def test_compute_card_is_quiet(self):
        self.assertFalse(warns([(NVIDIA, COMPUTE_3D)]))

    def test_mig_already_enabled_is_quiet(self):
        self.assertFalse(warns([(NVIDIA, VGA)], ["Enabled"]))

    def test_display_card_next_to_a_compute_card_is_quiet(self):
        self.assertFalse(warns([(NVIDIA, VGA), (NVIDIA, COMPUTE_3D)]))

    def test_no_nvidia_display_device_is_quiet(self):
        self.assertFalse(warns([]))
        self.assertFalse(warns([(INTEL, VGA), (NVIDIA, AUDIO)]))

    def test_configure_mig_warns_before_it_touches_apps(self):
        text = SCRIPTS[1].read_text()
        self.assertLess(text.index("if gpu_in_graphics_mode; then"),
                        text.index("midclt call docker.update"))


if __name__ == "__main__":
    unittest.main()
