"""Build offline; install once only with explicit opt-in for the dedicated AVD."""
import os
import re
import secrets
import sys
import tempfile
from pathlib import Path

from push_build import HERE, build

sys.path.insert(0, str(HERE.parent / 'connect-test'))
from run_cold import Emulator, ROOT, file_lock, guard, require, sdk_adb


def probe_pid(result):
    # Windows adb can return CRLF or CRCRLF, even for a successful probe.
    pid, = [m[1] for line in result.splitlines()
            if (m := re.fullmatch(r'INSTRUMENTATION_RESULT: probePid=([1-9][0-9]*)', line))]
    return pid


def main():
    require(sys.argv[1:] in (['--build-only'], ['--run-unum-test']), 'Explicit mode required')
    package = 'net.tinyrack.unum.pushprobe.p' + secrets.token_hex(10)
    folder = ROOT / 'out/runs' / package
    folder.mkdir(parents=True, exist_ok=False)
    apk = folder / 'push.apk'
    with tempfile.TemporaryDirectory(prefix='unum-push-') as work:
        build(Path(work), apk, package)
    require(apk.is_file() and not apk.is_symlink() and not folder.is_symlink(), 'Missing APK')
    print(folder, flush=True)
    if sys.argv[1] == '--build-only':
        return
    env = {k: v for k, v in os.environ.items() if not k.startswith(('ADB_', 'ANDROID_ADB_'))
           and k != 'ANDROID_SERIAL'}
    with file_lock(Path.home() / '.unum-test/unum_test.lock', timeout=180), \
            (folder / 'push.log').open('x', encoding='utf-8', newline='\n') as log:
        def record(line):
            print(line, flush=True)
            print(line, file=log, flush=True)

        device = Emulator(sdk_adb(env, sys.platform), env)
        guard(device)
        require(not device.shell('pm', 'list', 'packages', '-u', package), 'Not a fresh package')
        record(f'unum_test API 36 {device.serial} transport {device.transport} user 0 {package}')
        installed = device.run('install', '-R', '-t', '--user', '0', str(apk), timeout=120)
        require(installed.strip().splitlines()[-1:] == [b'Success'], 'Install not confirmed')
        record('Installed new signed testOnly APK; no requested permissions')
        pids = set()
        for phase, checks in [('deliver', 'Keystore, consent, Nimbus JWE, scope, expiry, filtering, replay, display TTL'),
                              ('resume', 'restored lease, durable replay rejection, one-shot tap'),
                              ('spent', 'spent tap persisted, fresh display, consent revoked')]:
            guard(device)
            result = device.run('shell', 'am', 'instrument', '-w', '--user', '0', '-e', 'phase', phase,
                                package + '/net.tinyrack.unum.push.PushProbe', timeout=90).decode()
            for line in result.splitlines():
                if re.fullmatch(r'INSTRUMENTATION_RESULT: status=FAIL [a-z-]+ [A-Za-z]+ [0-9]+', line):
                    record(line)
            require('INSTRUMENTATION_RESULT: status=PASS' in result.splitlines() and
                    'INSTRUMENTATION_CODE: -1' in result.splitlines(), 'Failed ' + phase)
            record(f'{phase}: instrumentation PASS, code -1')
            pid = probe_pid(result)
            require(pid not in pids, 'Process was reused')
            pids.add(pid)
            record(f'PASS {phase} pid {pid}: {checks}')
        record('PASS: three distinct instrumentation processes')


if __name__ == '__main__':
    main()
