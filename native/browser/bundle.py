"""Stage the host into an application build, never into a user's installation."""
import argparse
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile

from sdk import acquire, verify

SRC = Path(__file__).resolve().parent
ROOT = SRC.parents[1]
LOCK = json.loads((SRC / 'cef.lock.json').read_text())
MAC = Path('Helpers/Unum Browser.app')


def native_platform():
    cpu = {'x86_64': 'amd64', 'amd64': 'amd64', 'aarch64': 'arm64', 'arm64': 'arm64'}[platform.machine().lower()]
    system = {'linux': 'linux', 'win32': 'windows', 'darwin': 'darwin'}[sys.platform]
    return f'{system}-{cpu}'


def required(target):
    if target.startswith('darwin-'):
        contents = MAC / 'Contents'
        frameworks = contents / 'Frameworks'
        cef = frameworks / 'Chromium Embedded Framework.framework'
        yield contents / 'MacOS/Unum Browser'
        yield cef / 'Chromium Embedded Framework'
        yield cef / 'Libraries/libcef_sandbox.dylib'
        yield cef / 'Resources/icudtl.dat'
        for locale in ('en', 'en_GB', 'ja', 'ko'):
            yield cef / 'Resources' / f'{locale}.lproj/locale.pak'
        for kind in ('', ' (Alerts)', ' (GPU)', ' (Plugin)', ' (Renderer)'):
            name = 'Unum Browser Helper' + kind
            yield frameworks / (name + '.app') / 'Contents/MacOS' / name
        notices = contents / 'Resources'
    else:
        notices = Path('browser')
        programs = (['bootstrap.exe', 'unum_browser.dll', 'libcef.dll', 'chrome_elf.dll']
                    if target.startswith('windows-') else ['unum-browser', 'libcef.so'])
        for name in [*programs, 'resources.pak', 'icudtl.dat', 'v8_context_snapshot.bin']:
            yield notices / name
        for locale in ('en-US', 'en-GB', 'ja', 'ko'):
            yield notices / f'locales/{locale}.pak'
    for name in ('LICENSE.txt', 'CREDITS.html'):
        yield notices / name


def check(target, root):
    for name in required(target):
        path = root / name
        if not path.is_file() or not path.stat().st_size:
            raise ValueError(f'Missing or empty browser component: {path}')
        if (name.name == 'unum-browser' or name.parent.name == 'MacOS') and not os.access(path, os.X_OK):
            raise ValueError(f'Browser component not executable: {path}')


def stage(target, root, archive):
    if target != native_platform():
        raise ValueError(f'Build {target} on a native runner, got {native_platform()}')
    pin = LOCK['platforms'][target]
    work = ROOT / 'target/native-cef'
    work.mkdir(exist_ok=True, parents=True)
    sdk = verify(archive.resolve(), pin) if archive else acquire(work / 'cache', LOCK['version'], pin)
    mac = target.startswith('darwin-')
    relative = MAC if mac else Path('browser')
    dest = root / relative
    dest.parent.mkdir(parents=True, exist_ok=True)
    # Build on the same filesystem. Refuse to overwrite a foreign directory.
    with tempfile.TemporaryDirectory(dir=dest.parent, prefix='.cef-stage-') as tmp:
        tmp = Path(tmp)
        if target.startswith('windows-'):
            cmd = ['pwsh' if shutil.which('pwsh') else 'powershell.exe', '-NoProfile', '-File', SRC / 'build-windows.ps1']
        else:
            cmd = ['bash', SRC / ('build-macos' if mac else 'build-linux')]
        subprocess.run([*cmd, sdk, tmp], check=True)
        check(target, tmp)
        old = tmp / 'old'
        if dest.is_symlink():
            raise ValueError(f'Unexpected symlink: {dest}')
        if dest.exists():
            check(target, root)
            dest.rename(old)
        try:
            (tmp / relative).rename(dest)
        except OSError:
            if old.exists():
                old.rename(dest)
            raise
    print(f'Bundled CEF {LOCK["version"]} for {target}: {dest}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('target', choices=[*LOCK['platforms'], 'native'])
    parser.add_argument('bundle', type=Path, help='Build directory, or Unum.app/Contents on macOS')
    parser.add_argument('--archive', type=Path, help='Pinned local Minimal archive instead of download')
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    target = native_platform() if args.target == 'native' else args.target
    root = args.bundle.resolve(strict=True)
    if args.check:
        check(target, root)
    else:
        stage(target, root, args.archive)
