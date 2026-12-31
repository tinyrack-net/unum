"""Explicitly authorized two-process probe only. No retries or package replacement."""
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'scripts'))
from android_native import Emulator, sdk_adb
from verify_lock import file_lock


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def guard(d):
    # Emulator selects exactly one unum_test and rechecks its original ADB
    # transport before every operation. Ports and IDs change on a cold boot.
    require(re.fullmatch(r'emulator-[0-9]+', d.serial) and re.fullmatch(r'[1-9][0-9]*', d.transport),
            'Expected a pinned emulator transport')
    require(d.shell('am', 'get-current-user') == '0', 'Wrong user')
    for key, value in [('sys.boot_completed', '1'), ('ro.kernel.qemu', '1'),
                       ('ro.boot.qemu.avd_name', 'unum_test'), ('ro.build.version.sdk', '36')]:
        require(d.shell('getprop', key) == value, 'Mismatch: ' + key)


def main():
    require(sys.argv[1:] == ['--run-unum-test'], 'Explicit --run-unum-test required')
    output = subprocess.check_output([sys.executable, Path(__file__).with_name('build.py')],
                                     text=True, timeout=260)
    pkg, = set(re.findall(r'net\.tinyrack\.unum\.probe\.p[0-9a-f]{20}', output))
    folder = ROOT / 'out' / pkg
    apk = folder / 'probe.apk'
    require(apk.is_file() and not apk.is_symlink() and not folder.is_symlink(), 'Missing APK')
    env = {k:v for k,v in os.environ.items() if not k.startswith(('ADB_', 'ANDROID_ADB_'))
           and k != 'ANDROID_SERIAL'}
    with file_lock(Path.home() / '.unum-test/unum_test.lock', timeout=180):
        d = Emulator(sdk_adb(env, sys.platform), env)
        guard(d)
        require(not d.shell('pm', 'list', 'packages', '-u', pkg), 'Not a fresh package')
        with (folder / 'cold.log').open('x', encoding='utf-8', newline='\n') as log:
            def record(line):
                print(line, flush=True)
                print(line, file=log, flush=True)
            record(f'unum_test API 36 {d.serial} transport {d.transport} user 0 {pkg}')
            installed = d.run('install', '-t', '-R', '--user', '0', str(apk), timeout=120)
            require(installed.strip().splitlines()[-1:] == [b'Success'], 'Install not confirmed')
            pids = set()
            for phase in ['register', 'resume']:
                guard(d)
                record(phase)
                result = d.run('shell', 'am', 'instrument', '-w', '--user', '0', '-e', 'phase', phase,
                               pkg + '/net.tinyrack.unum.ConnectProbe', timeout=90).decode()
                lines = [x for x in result.splitlines() if x.startswith(('INSTRUMENTATION_RESULT: status=',
                         'INSTRUMENTATION_RESULT: probePid=', 'INSTRUMENTATION_CODE:'))]
                for line in lines:
                    record(line)
                require('INSTRUMENTATION_RESULT: status=PASS' in lines and 'INSTRUMENTATION_CODE: -1' in lines,
                        'Failed ' + phase)
                pid, = re.findall(r'^INSTRUMENTATION_RESULT: probePid=([1-9][0-9]*)$', '\n'.join(lines), re.M)
                require(pid not in pids, 'Process was reused')
                pids.add(pid)
            record('PASS: distinct instrumentation processes')


if __name__ == '__main__':
    main()
