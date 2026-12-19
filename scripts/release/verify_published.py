"""Compare published GitHub asset digests with both release manifests."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile


def verify(directory, tag, commit, assets):
    manifest = json.loads((directory / 'release.json').read_bytes())
    if tag != 'v' + manifest['version'] or commit != manifest['commit']:
        raise ValueError('Release version or commit mismatch')
    expected = dict(manifest['sha256'])
    if not expected:
        raise ValueError('Empty release')
    expected['release.json'] = hashlib.sha256((directory / 'release.json').read_bytes()).hexdigest()
    checksums = (directory / 'SHA256SUMS').read_bytes()
    lines = checksums.decode().splitlines()
    if sorted(lines) != sorted(f'{digest}  {name}' for name, digest in expected.items()):
        raise ValueError('SHA256SUMS does not match release.json')
    expected['SHA256SUMS'] = hashlib.sha256(checksums).hexdigest()
    if {a['name']: a['digest'] for a in assets} != {n: 'sha256:' + d for n, d in expected.items()}:
        raise ValueError('GitHub asset list or digest mismatch')


if __name__ == '__main__':
    tag = os.environ['GITHUB_REF_NAME']
    assets = json.loads(subprocess.check_output(['gh', 'release', 'view', tag, '--json', 'assets']))['assets']
    with tempfile.TemporaryDirectory() as directory:
        subprocess.run(['gh', 'release', 'download', tag, '-p', 'release.json', '-p', 'SHA256SUMS',
                        '-D', directory], check=True)
        verify(Path(directory), tag, os.environ['GITHUB_SHA'], assets)
