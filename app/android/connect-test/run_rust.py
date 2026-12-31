"""One explicitly authorized Android <-> Rust TestApp exchange, never a production endpoint."""
import os
from pathlib import Path
import queue
import re
import secrets
import subprocess
import sys
import tempfile
import threading

from build import build, TOOLS
from run_cold import Emulator, ROOT, file_lock, guard, require, sdk_adb


def exchange(device, package, binary, record):
    env = {k:v for k,v in os.environ.items() if k.upper() in {
        'SYSTEMROOT', 'WINDIR', 'TEMP', 'TMP', 'PATH', 'USERPROFILE', 'LOCALAPPDATA', 'APPDATA'}}
    test = 'connect::activation::tests::android_peer::android_mtls_me'
    with subprocess.Popen([binary, '--ignored', '--exact', test, '--nocapture', '--format', 'terse'],
                          env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, text=True) as proc:
        lines = queue.Queue()

        def read():
            for line in proc.stdout:
                if line.startswith('ANDROID '):
                    lines.put(line.strip())
            lines.put(None)

        threading.Thread(target=read, daemon=True).start()
        try:
            ready = lines.get(timeout=20) or ''
            match = re.fullmatch(r'ANDROID ([0-9]{4,5}) ([0-9a-f-]{36}) ([a-zA-Z0-9_-]{43})', ready)
            require(match, 'TestApp not ready')
            port, server, pin = match.groups()

            def instrument(phase):
                guard(device)
                result = device.run('shell', 'am', 'instrument', '-w', '--user', '0', '-e', 'phase', phase,
                    '-e', 'port', port, '-e', 'server', server, '-e', 'pin', pin,
                    package + '/net.tinyrack.unum.RustProbe', timeout=70).decode().splitlines()
                for line in result:
                    if line.startswith(('INSTRUMENTATION_RESULT: status=', 'INSTRUMENTATION_CODE:')):
                        record(phase + ' ' + line)
                require('INSTRUMENTATION_RESULT: status=PASS' in result and 'INSTRUMENTATION_CODE: -1' in result,
                        'Failed ' + phase)
                return result

            leaf, = [line.split('=', 1)[1] for line in instrument('leaf')
                     if line.startswith('INSTRUMENTATION_RESULT: leaf=')]
            require(re.fullmatch('[A-Za-z0-9_-]{43}', leaf), 'Invalid leaf digest')
            proc.stdin.write(leaf + '\n')
            proc.stdin.close()
            instrument('exchange')
            require(lines.get(timeout=10) == 'ANDROID approved activated owner-verified revoked', 'Peer failed')
            require(proc.wait(timeout=10) == 0, 'TestApp exit failure')
            record('PASS: TLS 1.3 claim/approve/poll, UCA1/UCO1, mux /api/me 200 owner match, restore, revoke')
        finally:
            if proc.poll() is None:
                proc.kill()  # Only the child test process created above.


def main():
    require(len(sys.argv) == 3 and sys.argv[1] == '--run-unum-test', 'Supply --run-unum-test <test binary>')
    binary = Path(sys.argv[2]).resolve(strict=True)
    require(binary.parent == ROOT / 'target/debug/deps' and re.fullmatch(r'unum_server-[0-9a-f]+\.exe', binary.name),
            'Expected local cargo test binary')
    package = 'net.tinyrack.unum.rustprobe.p' + secrets.token_hex(10)
    folder = ROOT / 'out' / package
    folder.mkdir(parents=True, exist_ok=False)
    apk = folder / 'probe.apk'
    with tempfile.TemporaryDirectory(prefix='unum-rust-probe-') as tmp:
        build(Path(tmp), apk, package, rust=True)
    permissions = subprocess.check_output([TOOLS / 'aapt2.exe', 'dump', 'permissions', apk], text=True)
    require(re.findall(r'android\.permission\.[A-Z_]+', permissions) == ['android.permission.INTERNET'],
            'Invalid permissions')
    env = {k:v for k,v in os.environ.items() if not k.startswith(('ADB_', 'ANDROID_ADB_'))
           and k != 'ANDROID_SERIAL'}
    with file_lock(Path.home() / '.unum-test/unum_test.lock', timeout=180):
        device = Emulator(sdk_adb(env, sys.platform), env)
        guard(device)
        require(not device.shell('pm', 'list', 'packages', '-u', package), 'Not a new package')
        with (folder / 'rust.log').open('x', encoding='utf-8', newline='\n') as log:
            def record(line):
                print(line, flush=True)
                print(line, file=log, flush=True)
            record(f'unum_test API 36 {device.serial} transport {device.transport} user 0 {package}')
            installed = device.run('install', '-t', '-R', '--user', '0', str(apk), timeout=120)
            require(installed.strip().splitlines()[-1:] == [b'Success'], 'Install not confirmed')
            exchange(device, package, binary, record)


if __name__ == '__main__':
    main()
