"""Build installation bundles for the current commit's published Linux images."""
import hashlib
import json
import os
import re
import shutil
import subprocess
import tarfile
import tempfile
import tomllib
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
DEPLOY = ROOT / 'deploy'
IMAGES = ('server', 'browser')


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
    shutil.copytree(DEPLOY / 'compose-pg', compose / 'compose-pg')
    broker = 'crates/core/src/runtime/pg_store/broker.sql'
    shutil.copyfile(ROOT / broker, compose / 'broker.sql')
    for filename in ('compose.external.yaml', 'compose.s3.yaml', 'compose.oidc.yaml', 'postgres-init.sql',
                     'compose.browser-disabled.yaml', 'compose.browser-external.yaml'):
        shutil.copyfile(DEPLOY / filename, compose / filename)
    template = (DEPLOY / '.env.example').read_text()
    template = re.sub(r'# Local development only:.*?\n\n', '', template, flags=re.S)
    template = template.replace('=change-me', '=').replace('deploy/', '')
    template = template.replace('UNUM_BIND=0.0.0.0', 'UNUM_BIND=127.0.0.1')
    (compose / '.env.example').write_text(template)
    docs = ROOT / 'scripts/release/compose'
    shutil.copyfile(docs / 'init.sh', compose / 'init.sh')
    instructions = (docs / 'README.md').read_text(encoding='utf-8')
    instructions += (
        '\nThe bundled PostgreSQL installs `./broker.sql` automatically on first initialization. '
        'For external PostgreSQL, have the DBA install `./broker.sql` once in `core` '
        'with stop-on-error before first startup.\n'
    )
    (compose / 'README.md').write_text(instructions, encoding='utf-8')
    source = (DEPLOY / 'compose.yaml').read_text()
    source = source.replace(f'../{broker}:', './broker.sql:')
    source = source[source.index('# Networks:'):].replace('deploy/.env', '.env')
    source = re.sub(r'^    build: .*\n', '', source, flags=re.M)
    for name, ref in images.items():
        source = source.replace(f'unum-{name}:${{UNUM_IMAGE_TAG:-dev}}', ref)
    (compose / 'compose.yaml').write_text(source)

    kube = directory / 'kubernetes'
    kube.mkdir()
    shutil.copyfile(ROOT / broker, kube / 'broker.sql')
    shutil.copytree(DEPLOY / 'security', kube / 'security')
    for file in (DEPLOY / 'kubernetes').rglob('*.yaml'):
        data = file.read_text()
        for name, ref in images.items():
            data = data.replace(f'image: unum-{name}:dev', f'image: {ref}')
        target = kube / file.relative_to(DEPLOY / 'kubernetes')
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(data)
    instructions = (DEPLOY / 'kubernetes/README.md').read_text(encoding='utf-8')
    instructions = instructions[instructions.index('Use a dedicated namespace'):].replace(' (source tree: `deploy/security/`)', '')
    instructions = instructions.replace(
        f'Use the bundled file or `{broker}` from the matching source revision.',
        'Use `./broker.sql` from this bundle.',
    )
    (kube / 'README.md').write_text('# Unum on Kubernetes\n\n' + instructions, encoding='utf-8')


def compose_services(directory, *, s3=False, context='default'):
    # Never interpolate the operator's AWS credentials or Compose overrides.
    allowed = {'PATH', 'HOME', 'SYSTEMROOT', 'USERPROFILE', 'TEMP', 'TMP', 'PROGRAMFILES',
               'PROGRAMDATA', 'APPDATA', 'LOCALAPPDATA', 'WINDIR', 'COMSPEC', 'PATHEXT',
               'HOMEDRIVE', 'HOMEPATH'}
    env = {k: v for k, v in os.environ.items() if k in allowed}
    cmd = ['docker', '--context', context, 'compose', '-f', 'compose.yaml']
    if s3:
        cmd.extend(['-f', 'compose.s3.yaml'])
        env.update(CORE_FILES_S3_BUCKET='offline-bucket', AWS_REGION='us-east-1')
    output = subprocess.check_output(cmd + ['config', '--format', 'json'], cwd=directory, env=env)
    return json.loads(output)['services']


def kustomize(directory):
    return subprocess.check_output(
        ['kubectl', '--context', 'offline', 'kustomize', str(directory)], encoding='utf-8',
    )


def verify(directory, images):
    expected = set(images.values())
    with tempfile.TemporaryDirectory() as tmp:
        copy = Path(tmp) / 'compose'
        shutil.copytree(directory / 'compose', copy)
        subprocess.run(['sh', 'init.sh'], cwd=copy, check=True)
        env = copy / '.env'
        if env.read_bytes() != (copy / '.env.example').read_bytes() or env.stat().st_mode & 0o077:
            raise ValueError('Expected a private copy of the environment template')
        refs = {'core': images['server'], 'browser': images['browser'], 'postgres': 'postgres:18.7'}
        for s3 in (False, True):
            services = compose_services(copy, s3=s3)
            if any('build' in item for item in services.values()) or any(
                    services[name]['image'] != ref for name, ref in refs.items()):
                raise ValueError('Compose must use prebuilt images for all Unum services')
            if bool(services['core']['environment'].get('CORE_FILES_S3_BUCKET')) != s3:
                raise ValueError('Unexpected Compose object storage')
    for path in ('kubernetes', 'kubernetes/base', 'kubernetes/overlays/pvc'):
        yaml = kustomize(directory / path)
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
    metadata = dict(version=version, commit=commit, images=images, sha256=assets)
    manifest = out / 'release.json'
    manifest.write_text(json.dumps(metadata, indent=2, sort_keys=True) + '\n')
    checksums = {**assets, manifest.name: sha256(manifest)}
    (out / 'SHA256SUMS').write_text(''.join(f'{digest}  {name}\n' for name, digest in checksums.items()))
    print(out)


if __name__ == '__main__':
    main()
