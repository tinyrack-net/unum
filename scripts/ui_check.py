"""Compile tinyrack_ui_check once per checker, dependency set and SDK."""

import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit
from urllib.request import url2pathname

APP = Path(__file__).resolve().parents[1] / 'app'
NAME = 'tinyrack_ui_check'
WINDOWS = os.name == 'nt'


def package_root(config):
    packages = json.loads(config.read_text(encoding='utf-8'))['packages']
    for package in packages:
        if package['name'] != 'tinyrack_ui':
            continue
        uri = urlsplit(package['rootUri'])
        if uri.scheme not in ('', 'file') or uri.query or uri.fragment:
            raise ValueError(f'Unsupported package URI: {uri.geturl()}')
        path = uri.path
        if uri.netloc and uri.netloc.lower() != 'localhost':
            if not WINDOWS:
                raise ValueError(f'Non-local package URI: {uri.geturl()}')
            path = f'//{uri.netloc}{path}'
        # url2pathname decodes UTF-8 escapes and handles /C:/ on Windows.
        return (config.parent / url2pathname(path)).resolve()
    raise ValueError(f'tinyrack_ui missing from {config}; run flutter pub get')


def flutter_sdk():
    launcher = 'flutter.bat' if WINDOWS else 'flutter'
    override = os.environ.get('UNUM_FLUTTER_ROOT') or os.environ.get('FLUTTER_ROOT')
    if override:
        candidates = [Path(override) / 'bin' / launcher]
    else:
        found = shutil.which(launcher)
        candidates = [Path(found)] if found else []
        candidates.extend(Path.home() / root / 'bin' / launcher for root in (
            '.local/share/mise/installs/flutter/latest', 'flutter', 'develop/flutter'))
    for candidate in candidates:
        flutter = candidate.resolve()
        if sys.platform == 'linux' and re.match(r'^/mnt/[a-z]/', str(flutter)):
            continue  # WSL may inherit Windows Flutter ahead of the Linux SDK.
        if flutter.is_file() and flutter.parent.name == 'bin':
            return flutter
    raise ValueError('Flutter SDK not found; set UNUM_FLUTTER_ROOT')


def cache_key(root, config, sdk, version):
    digest = hashlib.sha256()
    for value in (sys.platform, platform.machine(), root, sdk):
        digest.update(str(value).encode('utf-8') + b'\0')
    digest.update(version)
    # Relative package URIs (notably the app itself) stay relative across worktrees.
    inputs = [config, root / 'pubspec.yaml', root / 'bin' / f'{NAME}.dart',
              root / 'lib' / f'{NAME}.dart']
    inputs.extend(sorted((root / 'lib/src/check').rglob('*.dart')))
    for path in inputs:
        label = path.name if path == config else path.relative_to(root).as_posix()
        digest.update(label.encode('utf-8') + b'\0')
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()[:32]


def ready(path):
    return (not path.is_symlink() and path.is_file() and path.stat().st_size > 0
            and os.access(path, os.X_OK))


def compile_once(cache, key, command, env):
    exe = cache / (f'{NAME}-{key}' + ('.exe' if WINDOWS else ''))
    if ready(exe):
        return exe
    cache.mkdir(parents=True, exist_ok=True, mode=0o700)
    print(f'compiling {NAME} ({key}) once for all worktrees', file=sys.stderr)
    # Never expose a partially written executable, even across concurrent worktrees.
    with tempfile.TemporaryDirectory(dir=cache) as directory:
        tmp = Path(directory) / exe.name
        subprocess.run([*command, '-o', tmp], cwd=APP, env=env, check=True,
                       stdout=subprocess.DEVNULL)
        if not ready(tmp):
            raise ValueError(f'Compiler did not produce an executable: {tmp}')
        if not ready(exe):
            try:
                tmp.replace(exe)
            except PermissionError:  # Windows: a concurrent winner is already running.
                if not ready(exe):
                    raise
    return exe


def main(args):
    flutter = flutter_sdk()
    sdk = flutter.parent.parent
    env = dict(os.environ, FLUTTER_ROOT=str(sdk),
               PATH=str(flutter.parent) + os.pathsep + os.environ.get('PATH', ''))
    config = APP / '.dart_tool/package_config.json'
    if not config.is_file():
        subprocess.run([flutter, 'pub', 'get'], cwd=APP, env=env, check=True,
                       stdout=subprocess.DEVNULL)
    root = package_root(config)
    # Prefer the bundled binary to avoid passing compiler paths through cmd.exe.
    dart = sdk / 'bin/cache/dart-sdk/bin' / ('dart.exe' if WINDOWS else 'dart')
    if not dart.is_file():
        dart = flutter.with_name('dart.bat' if WINDOWS else 'dart')
    version = subprocess.check_output([dart, '--version'], cwd=APP, env=env,
                                      stderr=subprocess.STDOUT)
    key = cache_key(root, config, sdk, version)
    base = os.environ.get('XDG_CACHE_HOME') or (os.environ.get('LOCALAPPDATA') if WINDOWS else None)
    cache = Path(base or Path.home() / '.cache') / 'unum/ui-check'
    command = [dart, 'compile', 'exe', root / 'bin' / f'{NAME}.dart', '--packages', config]
    if WINDOWS and dart.suffix.lower() == '.bat':
        if any(c in str(arg) for arg in [*command, cache] for c in '\r\n&|<>^%!"()'):
            raise ValueError('Unsafe Windows batch path; use an initialized Flutter SDK')
    exe = compile_once(cache.resolve(), key, command, env)
    return subprocess.run([exe, *args], cwd=APP, env=env).returncode


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv[1:]))
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode)
    except (OSError, ValueError, KeyError) as error:
        sys.exit(f'ui-check: {error}')
