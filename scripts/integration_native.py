"""Platform-specific desktop and emulator adapters. No automatic host switching."""
import platform
import sys
from pathlib import Path

NATIVE = ('android', 'desktop-windows', 'desktop-linux')
_ARCH = {'x86_64': 'x64', 'amd64': 'x64', 'aarch64': 'arm64', 'arm64': 'arm64'}


def unsupported(name):
    if name == 'desktop-windows' and sys.platform != 'win32':
        return 'run desktop-windows directly from a Windows worktree'
    if name == 'desktop-linux' and sys.platform != 'linux':
        return 'run desktop-linux on Linux with Xvfb and D-Bus'
    if name.startswith('desktop-') and platform.machine().lower() not in _ARCH:
        return 'requires an x64 or arm64 Flutter desktop SDK'
    if name == 'android' and sys.platform not in ('win32', 'darwin', 'linux'):
        return 'requires an Android SDK and the dedicated unum_test emulator'
    return None


def command(name, env):
    reason = unsupported(name)
    if reason:
        raise ValueError(reason)
    if name == 'desktop-windows':
        return [sys.executable, 'scripts/windows_native.py']
    if name == 'android':
        return [sys.executable, 'scripts/android_native.py']
    if name != 'desktop-linux':
        raise ValueError('Unknown native suite')
    arch = _ARCH[platform.machine().lower()]
    root = Path(env['OUT'])
    if env.get('UNUM_TEST_TRANSPORT') == 'native':
        root = Path(env['XDG_RUNTIME_DIR'])
    env.update(HOME=str(root), XDG_CONFIG_HOME=str(root / 'config'), XDG_DATA_HOME=str(root / 'data'),
               XDG_CACHE_HOME=str(root / 'cache'), UNUM_TEST_BASE=env['BASE'], UNUM_TEST_ROOT=str(root / 'root'), GDK_BACKEND='x11',
               UNUM_TEST_POD_XVFB=env.get('CAPTURE_POD') or '0')
    return ['xvfb-run', '-a', 'dbus-run-session', '--', f'app/build/linux/{arch}/debug/bundle/unum']


def linux_build(step, target, server):
    return step('flutter', 'build', 'linux', '--debug', '-t', 'integration_test/desktop_test.dart',
                cwd='app', UNUM_SERVER=server, UNUM_ENVD=str(target / 'release' / 'envd'))
