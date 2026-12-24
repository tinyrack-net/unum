"""Native Windows desktop integration leaf. The caller holds the build locks."""

import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import time

from verify_host import native

ROOT = Path(__file__).resolve().parents[1]
DIAGNOSTIC = re.compile(r'^(ok|FAIL|Not run)|Expected|Actual|reason|Exception|integration_test.*dart|'
                        r'package:unum_app|finder|Native Pod|Bad state|windows turns', re.I)


def inputs(env):
    base = env.get('BASE', '')
    address = re.fullmatch(r'http://127\.0\.0\.1:([1-9][0-9]{0,4})', base)
    if not address or int(address[1]) > 65535:
        raise ValueError('Expected BASE on a private loopback port')
    port = env.get('MOCK_LLM_PORT', '')
    if not re.fullmatch('[1-9][0-9]{0,4}', port) or int(port) > 65535:
        raise ValueError('Invalid MOCK_LLM_PORT')
    out = Path(env.get('OUT', ''))
    if not out.is_absolute() or out.drive.startswith('\\\\'):
        raise ValueError('Expected an absolute local OUT directory')
    out.mkdir(parents=True, exist_ok=True)
    if any(out.iterdir()):
        raise ValueError('Expected an empty suite OUT directory')
    return base, port, out.resolve()


def run(argv, cwd, env, timeout, stdout=None):
    # A timed-out SDK shim or GUI process can leave cargo, envd or the server
    # behind. Stop only this invocation's tree, before releasing the locks.
    if timeout <= 0:
        raise RuntimeError('desktop-windows: exceeded 1200 s overall timeout')
    process = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=stdout)
    try:
        return process.wait(timeout=timeout)
    except BaseException:
        if process.poll() is None:
            try:
                kill = Path(os.environ['SystemRoot']) / 'System32' / 'taskkill.exe'
                subprocess.run([str(kill), '/PID', str(process.pid), '/T', '/F'], timeout=15, check=True)
            finally:
                if process.poll() is None:
                    process.kill()
                process.wait(timeout=10)
        raise


def build(app, env, deadline):
    target = (ROOT / (env.get('CARGO_TARGET_DIR') or 'target')).resolve()
    build_env = {k: v for k, v in env.items() if not k.upper().startswith(
        ('UNUM_', 'ENVD_', 'LLM_', 'CORE_', 'BROWSER_', 'MOCK_', 'DART_DEFINES'))}
    build_env['CARGO_TARGET_DIR'] = str(target)

    def step(cwd, *args):
        argv, extra = native(args, windows=True)
        print('+', *args, flush=True)
        if run(argv, cwd, {**build_env, **extra}, deadline - time.monotonic()):
            raise RuntimeError('Failed: ' + ' '.join(args))

    step(ROOT, 'cargo', 'build', '--release', '-p', 'envd')
    step(ROOT, 'cargo', 'build', '-p', 'unum-core')
    build_env.update(UNUM_SERVER=str((target / 'debug/unum-server.exe').resolve(strict=True)),
                     UNUM_ENVD=str((target / 'release/envd.exe').resolve(strict=True)))
    step(app, 'flutter', 'pub', 'get')
    step(app, 'flutter', 'build', 'windows', '--debug', '-t', 'integration_test/desktop_test.dart')


def desktop(env):
    base, port, out = inputs(env)
    arch = {'amd64': 'x64', 'x86_64': 'x64', 'arm64': 'arm64'}.get(platform.machine().lower())
    if not arch:
        raise RuntimeError('Unsupported Windows architecture')
    app = ROOT / 'app'
    deadline = time.monotonic() + 1200
    build(app, env, deadline)
    bundle = app / 'build/windows' / arch / 'runner/Debug'
    for name in ('unum.exe', 'unum-server.exe', 'envd.exe'):
        path = bundle / name
        if not path.is_file() or path.resolve() != path:
            raise RuntimeError(f'Missing or redirected Windows bundle executable: {name}')

    # Do not pass build credentials, provider settings or database URLs to the
    # test app and its local server/shell. Keep the host tools available.
    system = {'SYSTEMROOT', 'WINDIR', 'SYSTEMDRIVE', 'COMSPEC', 'PATH', 'PATHEXT',
              'USERNAME', 'COMPUTERNAME', 'PROGRAMDATA', 'PROGRAMFILES',
              'PROGRAMFILES(X86)', 'PROGRAMW6432', 'PSMODULEPATH', 'PROCESSOR_ARCHITECTURE'}
    child = {k: v for k, v in env.items() if k.upper() in system}
    for key in ('APPDATA', 'LOCALAPPDATA', 'TEMP'):
        folder = out / key
        folder.mkdir()
        child[key] = str(folder)
    root = out / 'root'
    root.mkdir()
    child.update(HOME=str(root), USERPROFILE=str(root), TMP=child['TEMP'], UNUM_TEST_ROOT=str(root), UNUM_TEST_BASE=base,
                 MOCK_LLM_PORT=port, OUT=str(out))
    if env.get('UNUM_TEST_WSL_GUEST') == 'unum_test':
        child['UNUM_TEST_WSL_GUEST'] = 'unum_test'
    log = out / 'desktop-test.log'
    # stderr and build output go to the parent suite log, never the success check.
    with log.open('xb') as stdout:
        status = run([str(bundle / 'unum.exe')], app, child, min(120, deadline - time.monotonic()), stdout)
    success = False
    with log.open(encoding='utf-8', errors='replace') as lines:
        for line in lines:
            if DIAGNOSTIC.search(line):
                print(line.rstrip())
            if line.rstrip() == 'ok   desktop test':
                success = True
    if not success:
        raise RuntimeError('desktop test: missing success marker')
    return status


def main():
    if sys.platform != 'win32':
        print('FAIL native desktop test requires Windows')
        return 2
    try:
        return desktop(os.environ)
    except subprocess.TimeoutExpired as exc:
        print(f'FAIL desktop-windows: timed out after {exc.timeout:g} s')
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as exc:
        print('FAIL desktop-windows:', exc)
    return 1


if __name__ == '__main__':
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.exit(main())
