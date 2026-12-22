"""Build installation bundles for the current commit's published Linux images."""
import hashlib
import json
import re
import shutil
import subprocess
import tarfile
import tempfile
import tomllib
from pathlib import Path

import envd

ROOT = Path(__file__).resolve().parents[2]
DEPLOY = ROOT / 'deploy'
IMAGES = ('server', 'browser', 'sandbox')


def resolve(name, commit):
    repository = f'ghcr.io/tinyrack-net/unum-{name}'
    manifest = json.loads(subprocess.check_output([
        'docker', 'buildx', 'imagetools', 'inspect', '--format', '{{json .Manifest}}',
        f'{repository}:sha-{commit}',
    ]))
    platforms = sorted(m['platform']['os'] + '/' + m['platform']['architecture']
                       for m in manifest['manifests'])
    digest = manifest['digest']
    if platforms != ['linux/amd64', 'linux/arm64'] or not re.fullmatch(r'sha256:[0-9a-f]{64}', digest):
        raise ValueError(f'Unexpected manifest for {repository}')
    return f'{repository}@{digest}'


def render(directory, images):
    compose = directory / 'compose'
    compose.mkdir()
    shutil.copytree(DEPLOY / 'security', compose / 'security')
    for filename in ('compose.external.yaml', 'compose.oidc.yaml', 'postgres-init.sql',
                     'compose.browser-disabled.yaml', 'compose.browser-external.yaml'):
        shutil.copyfile(DEPLOY / filename, compose / filename)
    template = (DEPLOY / '.env.example').read_text()
    template = re.sub(r'# Local development only:.*?\n\n', '', template, flags=re.S)
    template = template.replace('=change-me', '=').replace('deploy/', '')
    template = template.replace('UNUM_BIND=0.0.0.0', 'UNUM_BIND=127.0.0.1')
    (compose / '.env.example').write_text(template)
    for filename in ('init.sh', 'README.md'):
        shutil.copyfile(ROOT / 'scripts/release/compose' / filename, compose / filename)
    source = (DEPLOY / 'compose.yaml').read_text()
    source = source[source.index('# Networks:'):].replace('deploy/.env', '.env')
    source = re.sub(r'^    build: .*\n', '', source, flags=re.M)
    for name, ref in images.items():
        source = source.replace(f'unum-{name}:${{UNUM_IMAGE_TAG:-dev}}', ref)
    (compose / 'compose.yaml').write_text(source)

    kube = directory / 'kubernetes'
    kube.mkdir()
    for file in (DEPLOY / 'kubernetes').glob('*.yaml'):
        data = file.read_text()
        for name, ref in images.items():
            data = data.replace(f'image: unum-{name}:dev', f'image: {ref}')
        (kube / file.name).write_text(data)
    instructions = (DEPLOY / 'kubernetes/README.md').read_text()
    instructions = instructions[instructions.index('Use a dedicated namespace'):]
    (kube / 'README.md').write_text('# Unum on Kubernetes\n\n' + instructions.replace('-k deploy/kubernetes', '-k .'))


def verify(directory, images):
    expected = set(images.values())
    with tempfile.TemporaryDirectory() as tmp:
        copy = Path(tmp) / 'compose'
        shutil.copytree(directory / 'compose', copy)
        subprocess.run(['sh', 'init.sh'], cwd=copy, check=True)
        tokens = [line.split('=', 1)[1] for line in (copy / '.env').read_text().splitlines()
                  if re.fullmatch(r'[A-Z_]+_TOKEN=[0-9a-f]{64}', line)]
        if len(tokens) != 1 or (copy / '.env').stat().st_mode & 0o077:
            raise ValueError('Expected one private pairing token')
        config = json.loads(subprocess.check_output([
            'docker', 'compose', '--profile', 'postgres', 'config', '--format', 'json',
        ], cwd=copy))
        services = config['services']
        refs = {'core': images['server']}
        refs.update(browser=images['browser'], sandbox=images['sandbox'])
        if any('build' in item for item in services.values()) or any(
                services[name]['image'] != ref for name, ref in refs.items()):
            raise ValueError('Compose must use prebuilt images for all Unum services')
    yaml = subprocess.check_output(['kubectl', '--context', 'offline', 'kustomize',
                                    str(directory / 'kubernetes')], text=True)
    if set(re.findall(r'^\s*(?:- )?image: (\S+)', yaml, re.M)) != expected:
        raise ValueError('Unexpected Kubernetes images')


def sha256(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def main():
    version = tomllib.loads((ROOT / 'Cargo.toml').read_text())['workspace']['package']['version']
    commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
    images = {name: resolve(name, commit) for name in IMAGES}
    out = ROOT / 'out' / 'release' / commit
    out.mkdir(parents=True, exist_ok=True)
    assets = {}
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        render(directory, images)
        verify(directory, images)
        for kind in ('compose', 'kubernetes'):
            file = out / f'unum-{version}-{kind}.tar.gz'
            with tarfile.open(file, 'w:gz') as archive:
                archive.add(directory / kind, arcname=f'unum-{kind}')
            assets[file.name] = sha256(file)
    for platform in envd.TARGETS:
        name = envd.filename(platform, version)
        file = out / name
        shutil.copyfile(ROOT / 'out/envd' / name, file)
        assets[name] = sha256(file)
    formats = {'linux': ['.AppImage', '.deb'], 'windows': ['-setup.exe', '.zip'], 'darwin': ['.dmg']}
    for platform in envd.TARGETS:
        for suffix in formats[platform.split('-')[0]]:
            name = f'unum-{version}-{platform}{suffix}'
            file = out / name
            shutil.copyfile(ROOT / 'out/desktop' / name, file)
            assets[name] = sha256(file)
    for suffix in ('android-universal.apk', 'ios-unsigned.ipa'):
        name = f'unum-{version}-{suffix}'
        file = out / name
        shutil.copyfile(ROOT / 'out/mobile' / name, file)
        assets[name] = sha256(file)
    metadata = dict(version=version, commit=commit, images=images, sha256=assets)
    manifest = out / 'release.json'
    manifest.write_text(json.dumps(metadata, indent=2, sort_keys=True) + '\n')
    checksums = {**assets, manifest.name: sha256(manifest)}
    (out / 'SHA256SUMS').write_text(''.join(f'{digest}  {name}\n' for name, digest in checksums.items()))
    print(out)


if __name__ == '__main__':
    main()
