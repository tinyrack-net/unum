"""Build the native server and verify desktop payloads before distribution."""
import argparse
import filecmp
import json
import os
import subprocess
import sys
from pathlib import Path

import envd


def build(platform):
    target = envd.TARGETS[platform]
    subprocess.run(['rustup', 'target', 'add', target], check=True)
    subprocess.run(['cargo', 'build', '--locked', '--release', '--target', target,
                    '-p', 'unum-core', '--bin', 'unum-server'], check=True)
    name = 'unum-server.exe' if platform.startswith('windows-') else 'unum-server'
    server = (Path(os.environ.get('CARGO_TARGET_DIR', 'target')) / target / 'release' / name).resolve(strict=True)
    with open(os.environ['GITHUB_ENV'], 'a', encoding='utf-8') as env:
        print(f'UNUM_SERVER={server}', file=env)


def verify(platform, bundle):
    subprocess.run([sys.executable, Path(__file__).resolve().parents[2] / 'native/browser/bundle.py',
                    platform, bundle, '--check'], check=True)
    mac = platform.startswith('darwin-')
    binaries = bundle / 'MacOS' if mac else bundle
    web = (bundle / 'Resources' if mac else bundle) / 'web'
    server = binaries / ('unum-server.exe' if platform.startswith('windows-') else 'unum-server')
    for source, packaged in [('UNUM_ENVD', binaries / envd.executable(platform)), ('UNUM_SERVER', server)]:
        if not os.access(packaged, os.X_OK) or not filecmp.cmp(os.environ[source], packaged, shallow=False):
            raise ValueError(f'Invalid packaged executable: {packaged}')
    original = Path('app/build/web')
    for name in ('index.html', 'flutter_bootstrap.js', 'main.dart.js'):
        if not (original / name).stat().st_size:
            raise ValueError(f'Empty web asset: {name}')
    for asset in original.rglob('*'):
        if asset.is_file() and not filecmp.cmp(asset, web / asset.relative_to(original), shallow=False):
            raise ValueError(f'Invalid packaged web asset: {asset}')
    version = subprocess.check_output([server, '--version'], text=True, timeout=10).strip()
    if version != 'unum-core ' + os.environ['VERSION']:
        raise ValueError(f'Unexpected server version: {version}')
    output = subprocess.check_output([server, 'runtime'], input=b'{"code":"return 42"}\n', timeout=10)
    if json.loads(output)['Done']['result'] != 42:
        raise ValueError('Packaged JavaScript worker failed')
    print(f'Verified {platform}: {version}, worker, envd and web client')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='action', required=True)
    commands.add_parser('build').add_argument('platform', choices=envd.TARGETS)
    check = commands.add_parser('verify')
    check.add_argument('platform', choices=envd.TARGETS)
    check.add_argument('bundle', type=Path)
    args = parser.parse_args()
    if args.action == 'build':
        build(args.platform)
    else:
        verify(args.platform, args.bundle)
