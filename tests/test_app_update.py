"""Exercise the real shell helpers and assignment loop without middleware."""
import json
import os
import re
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import tempfile
import time
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / 'scripts/configure-mig.sh'
SOURCE = SCRIPT.read_text()
HELPERS = SOURCE[SOURCE.index('run_with_elapsed_capture() {'):SOURCE.index('profile_label() {')]
HELPERS += re.search(r'^restart_stopped_apps\(\) \{\n.*?^\}\n', SOURCE, re.M | re.S).group(0)
LOOP = SOURCE[SOURCE.index('for i in "${!STAGED_APP[@]}"; do',
                           SOURCE.index('# --- Apply through middleware')):]
FAKE_CLIENT = '''
import json, os, pathlib, time
if os.environ.get('MODE') == 'import':
    raise ImportError('deliberate')
class ClientException(Exception):
    pass
class Client:
    def __enter__(self):
        if os.environ.get('MODE') == 'connect':
            raise OSError('unavailable')
        return self
    def __exit__(self, *args):
        pass
    def call(self, method, app, payload, **kwargs):
        files = list(pathlib.Path(os.environ['TMPDIR']).iterdir())
        assert files and all(p.stat().st_mode & 0o077 == 0 for p in files)
        with open(os.environ['RECORD'], 'a') as out:
            out.write(json.dumps([method, app, payload, kwargs]) + '\\n')
        if os.environ.get('MODE') == 'job':
            raise ClientException('[EINVAL] values.resources: invalid selection')
        if os.environ.get('MODE') == 'wait':
            pathlib.Path(os.environ['READY']).write_text(str(os.getpid()))
            time.sleep(60)
'''


@unittest.skipUnless(sys.platform.startswith('linux'), 'requires the TrueNAS/Linux system Python layout')
class AppUpdate(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / 'tmp').mkdir()
        (self.root / 'truenas_api_client.py').write_text(FAKE_CLIENT)
        self.env = dict(os.environ, PYTHONPATH=str(self.root),
                        TMPDIR=str(self.root / 'tmp'), RECORD=str(self.root / 'record'),
                        READY=str(self.root / 'ready'), MODE='')

    def shell(self, body, prefix=''):
        return 'set -euo pipefail\nELAPSED=0\nCAPTURED_OUT=""\nSTOPPED_APPS=()\n' + HELPERS + '\n' + prefix + '\n' + body

    def run_shell(self, body, prefix=''):
        result = subprocess.run(['bash'], input=self.shell(body, prefix),
                                text=True, capture_output=True, env=self.env, timeout=15)
        self.assertEqual(list((self.root / 'tmp').iterdir()), [], result.stderr)
        return result

    def payload(self, value):
        file = self.root / 'input.json'
        file.write_text(value)
        return 'payload=$(cat ' + shlex.quote(str(file)) + ')\n'

    def calls(self):
        record = self.root / 'record'
        return [json.loads(line) for line in record.read_text().splitlines()] if record.exists() else []

    def test_payload_boundaries_and_wrapper(self):
        for size in (4095, 4096, 4097, 10240):
            with self.subTest(size=size):
                base = json.dumps({'values': {'text': 'quote " newline\n snow 雪'}})
                value = base[:-2] + ' ' * (size - len(base.encode())) + base[-2:]
                # Whitespace before closing braces keeps the JSON valid and exact-sized.
                self.assertEqual(len(value.encode()), size)
                p = self.run_shell(self.payload(value) + '''
if run_with_elapsed_capture applying app_update example "$payload"; then
    printf '%s' "$CAPTURED_OUT"
else
    printf '%s' "$CAPTURED_OUT" >&2
    exit 1
fi
''')
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertEqual(self.calls()[-1], ['app.update', 'example', json.loads(value), {'job': True}])

    def test_errors_and_no_fallback(self):
        for mode, expected in [('import', 'cannot import'), ('connect', 'OSError'),
                               ('job', 'values.resources: invalid selection')]:
            with self.subTest(mode=mode):
                self.env['MODE'] = mode
                before = len(self.calls())
                p = self.run_shell('''
if run_with_elapsed_capture applying app_update example '{"values": {}}'; then exit 99; fi
printf '%s' "$CAPTURED_OUT" >&2
exit 1
''', 'midclt() { echo UNEXPECTED_FALLBACK >&2; return 99; }')
                self.assertEqual(p.returncode, 1)
                self.assertIn(expected, p.stderr)
                self.assertNotIn('UNEXPECTED_FALLBACK', p.stderr)
                self.assertEqual(len(self.calls()) - before, int(mode == 'job'))

    def test_temp_and_json_failures_never_call_client(self):
        cases = [('', 'broken JSON'), ('mktemp() { return 1; }', '{"values": {}}'),
                 ('mktemp() { printf /dev/full; }; rm() { return 0; }', '{"values": {}}')]
        for prefix, value in cases:
            if '/dev/full' in prefix and not Path('/dev/full').exists():
                continue
            with self.subTest(prefix=prefix):
                p = self.run_shell('if app_update example ' + shlex.quote(value) +
                                   '; then exit 99; else exit $?; fi', prefix)
                self.assertNotEqual(p.returncode, 0)
                self.assertNotEqual(p.returncode, 99)
                self.assertEqual(self.calls(), [])

    def test_cleanup_failure_does_not_retry_update(self):
        # Keep the deliberately leaked file inside this test's private directory.
        p = subprocess.run(['bash'], input=self.shell('''
if app_update example '{"values": {}}'; then exit 99; else exit $?; fi
''', 'rm() { return 1; }'), text=True, capture_output=True, env=self.env, timeout=15)
        self.assertEqual(p.returncode, 1)
        self.assertIn('could not remove', p.stderr)
        self.assertEqual(len(self.calls()), 1)

    def test_wrapper_preserves_status_and_previous_traps(self):
        p = self.run_shell('''
trap ':' INT
trap ':' TERM
before_int=$(trap -p INT)
before_term=$(trap -p TERM)
fail() { echo useful-error >&2; return 23; }
if run_with_elapsed_capture applying fail; then exit 99; else rc=$?; fi
[ "$rc" = 23 ]
[ "$CAPTURED_OUT" = useful-error ]
[ "$(trap -p INT)" = "$before_int" ]
[ "$(trap -p TERM)" = "$before_term" ]
''')
        self.assertEqual(p.returncode, 0, p.stderr)

    def test_signals_stop_wrapper_and_client(self):
        for sig in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(signal=sig):
                self.env['MODE'] = 'wait'
                ready = self.root / 'ready'
                ready.unlink(missing_ok=True)
                script = self.root / 'signal.sh'
                script.write_text(self.shell('''
if run_with_elapsed_capture applying app_update example '{"values": {}}'; then :; fi
echo SHOULD_NOT_CONTINUE
'''))
                p = subprocess.Popen(['bash', str(script)], text=True, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=self.env, start_new_session=True)
                try:
                    deadline = time.monotonic() + 5
                    while not ready.exists() and time.monotonic() < deadline:
                        time.sleep(.02)
                    self.assertTrue(ready.exists())
                    p.send_signal(sig)
                    stdout, stderr = p.communicate(timeout=5)
                    self.assertEqual(p.returncode, 128 + sig, stderr)
                    self.assertNotIn('SHOULD_NOT_CONTINUE', stdout)
                    self.assertEqual(list((self.root / 'tmp').iterdir()), [])
                    with self.assertRaises(ProcessLookupError):
                        os.kill(int(ready.read_text()), 0)
                finally:
                    try:
                        os.killpg(p.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    p.communicate()

    def test_real_assignment_preserves_config_and_recovers_failures(self):
        cfg = {'resources': {'limits': {'memory': 2048}, 'gpus': {'other': True}},
               'frigate': {'privileged': True, 'additional_envs': [
                   {'name': 'KEEP', 'value': 'x' * 10000},
                   {'name': 'CUDA_VISIBLE_DEVICES', 'value': 'old'}]}}
        config = self.root / 'config'
        config.write_text(json.dumps(cfg))
        for failure in ('none', 'read', 'json', 'job'):
            with self.subTest(failure=failure):
                self.env['CONFIG'] = str(config)
                self.env['FAILURE'] = failure
                self.env['MODE'] = 'job' if failure == 'job' else ''
                before = len(self.calls())
                prefix = '''
midclt() {
    case "$*" in
        'call app.config example')
            [ "$FAILURE" != read ] || return 1
            if [ "$FAILURE" = json ]; then echo INVALID; else cat "$CONFIG"; fi ;;
        'call -j app.start example') echo RESTORED >&2 ;;
        'call -j app.stop example') echo STOPPED >&2 ;;
        *) echo UNEXPECTED_CALL >&2; return 99 ;;
    esac
}
STAGED_APP=(example)
STAGED_UUID=(MIG-new)
STAGED_DEV=(1)
STAGED_DTYPE=(test)
GPU_APPS_INFO='example|RUNNING'
PCI_SLOT=slot
'''
                p = self.run_shell(LOOP, prefix)
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertEqual(len(self.calls()) - before, int(failure in ('none', 'job')))
                if failure != 'none':
                    self.assertIn('RESTORED', p.stderr)
                    if failure != 'job':
                        self.assertNotIn('STOPPED', p.stderr)
                else:
                    values = self.calls()[-1][2]['values']
                    self.assertEqual(values['resources']['limits'], cfg['resources']['limits'])
                    self.assertTrue(values['resources']['gpus']['other'])
                    self.assertTrue(values['frigate']['privileged'])
                    self.assertEqual(values['frigate']['additional_envs'], [
                        cfg['frigate']['additional_envs'][0],
                        {'name': 'CUDA_VISIBLE_DEVICES', 'value': 'MIG-new'}])

    def test_stopped_app_is_not_started_on_update_failure(self):
        self.env['MODE'] = 'job'
        p = self.run_shell(LOOP, '''
midclt() {
    case "$*" in
        'call app.config example') echo '{}' ;;
        *) echo UNEXPECTED_CALL >&2; return 99 ;;
    esac
}
STAGED_APP=(example)
STAGED_UUID=(MIG-new)
STAGED_DEV=(1)
STAGED_DTYPE=(test)
GPU_APPS_INFO='example|STOPPED'
PCI_SLOT=slot
''')
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn('Applying GPU config... FAILED', p.stdout)
        self.assertNotIn('UNEXPECTED_CALL', p.stderr)
        self.assertEqual(len(self.calls()), 1)

    def test_preflight_before_destructive_work_and_skip_option(self):
        preflight = SOURCE[SOURCE.index('if $CATALOG_MIG && ! $SKIP_APP_MAPPING; then'):
                           SOURCE.index('# --- Wait for the TrueNAS app service')]
        self.env['MODE'] = 'import'
        for catalog, skip, expected in [('true', 'true', 0), ('true', 'false', 1),
                                         ('false', 'true', 0), ('false', 'false', 0)]:
            with self.subTest(catalog=catalog, skip=skip):
                p = self.run_shell('CATALOG_MIG=' + catalog + '\nSKIP_APP_MAPPING=' + skip + '\n' + preflight)
                self.assertEqual(p.returncode, expected, p.stderr)
        self.assertLess(SOURCE.index('CATALOG_MIG=true'), SOURCE.index(preflight))
        self.assertLess(SOURCE.index(preflight), SOURCE.index('GPU_APPS_INFO=""'))


if __name__ == '__main__':
    unittest.main()
