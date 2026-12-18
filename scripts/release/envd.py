"""Package a tested envd binary once, or extract it for a desktop build."""
import argparse
import os
import shutil
import subprocess
import tarfile
import zipfile
from pathlib import Path

TARGETS = {
    'linux-amd64': 'x86_64-unknown-linux-gnu',
    'linux-arm64': 'aarch64-unknown-linux-gnu',
    'darwin-amd64': 'x86_64-apple-darwin',
    'darwin-arm64': 'aarch64-apple-darwin',
    'windows-amd64': 'x86_64-pc-windows-msvc',
    'windows-arm64': 'aarch64-pc-windows-msvc',
}


def filename(platform, version):
    suffix = 'zip' if platform.startswith('windows-') else 'tar.gz'
    return f'envd-{version}-{platform}.{suffix}'


def package(platform, destination):
    target = TARGETS[platform]
    subprocess.run(['rustup', 'target', 'add', target], check=True)
    subprocess.run(['cargo', 'build', '--release', '--locked', '-p', 'envd', '--target', target], check=True)
    binary = Path(os.environ.get('CARGO_TARGET_DIR', 'target')) / target / 'release' / executable(platform)
    if destination.suffix == '.zip':
        with zipfile.ZipFile(destination, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
            archive.write(binary, binary.name)
    else:
        with tarfile.open(destination, 'w:gz') as archive:
            archive.add(binary, arcname=binary.name)


def executable(platform):
    return 'envd.exe' if platform.startswith('windows-') else 'envd'


def unpack(archive, platform, folder):
    name = executable(platform)
    output = folder / name
    folder.mkdir(parents=True, exist_ok=True)
    if archive.suffix == '.zip':
        with zipfile.ZipFile(archive) as bundle:
            if bundle.namelist() != [name]:
                raise ValueError(f'Invalid contents: {archive}')
            with bundle.open(name) as src, output.open('wb') as dst:
                shutil.copyfileobj(src, dst)
    else:
        with tarfile.open(archive, 'r:gz') as bundle:
            if bundle.getnames() != [name] or not bundle.getmember(name).isfile():
                raise ValueError(f'Invalid contents: {archive}')
            with bundle.extractfile(name) as src, output.open('wb') as dst:
                shutil.copyfileobj(src, dst)
        output.chmod(0o755)
    return output.resolve()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['build', 'extract'])
    parser.add_argument('platform', choices=TARGETS)
    parser.add_argument('version')
    args = parser.parse_args()
    folder = Path('out/envd')
    folder.mkdir(parents=True, exist_ok=True)
    archive = folder / filename(args.platform, args.version)
    if args.action == 'build':
        package(args.platform, archive)
    binary = unpack(archive, args.platform, folder / args.platform)
    actual = subprocess.check_output([str(binary), '--version'], text=True).strip()
    if actual != f'envd {args.version}':
        raise SystemExit(f'Unexpected version: {actual}')
    subprocess.run([str(binary), '--help'], check=True, stdout=subprocess.DEVNULL)
    print(f'{binary}: {actual}')
    if args.action == 'extract' and 'GITHUB_ENV' in os.environ:
        with open(os.environ['GITHUB_ENV'], 'a', encoding='utf-8') as env:
            print(f'UNUM_ENVD={binary}', file=env)


if __name__ == '__main__':
    main()
