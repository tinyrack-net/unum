"""Extend a published server index with one exact, tag-pinned platform build."""
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

from envd import TARGETS, filename
from verify_published import verify


INDEX = ('release.json', 'SHA256SUMS')


def expected(version, platform):
    prefix = 'unum-' + version + '-'
    if platform in ('ios', 'android'):
        name = 'ios-unsigned.ipa' if platform == 'ios' else 'android-universal.apk'
        return {prefix + name: 'mobile-' + platform}
    if platform not in TARGETS:
        raise ValueError('Unknown platform')
    formats = {'linux': ['.AppImage', '.deb'], 'windows': ['-setup.exe', '.zip'], 'darwin': ['.dmg']}
    return {filename(platform, version): 'envd-' + platform,
            **{prefix + platform + ext: 'desktop-' + platform for ext in formats[platform.split('-')[0]]}}


def signature(manifest, public):
    if not public and 'update_signature' not in manifest:
        return
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
    key = Ed25519PublicKey.from_public_bytes(base64.b64decode(public, validate=True))
    lines = ['unum-updates-v1', manifest['version']]
    lines.extend(f'{d}  {n}' for n, d in sorted(manifest['sha256'].items()))
    key.verify(base64.b64decode(manifest['update_signature'], validate=True),
               ('\n'.join(lines) + '\n').encode('ascii'))


def digest(path):
    if path.is_symlink() or not path.is_file() or not path.stat().st_size:
        raise ValueError(f'Invalid asset {path.name}')
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def collect(root, version, platform):
    names = expected(version, platform)
    files = {name: root / folder / name for name, folder in names.items()}
    if {p for p in root.rglob('*') if not p.is_dir()} != set(files.values()):
        raise ValueError('Unexpected or missing platform assets')
    return files


def merge(directory, tag, commit, assets, hashes, public):
    # A previously interrupted upload can have unindexed files from this same
    # artifact. Never sign arbitrary extra files or overwrite different bytes.
    manifest = json.loads((directory / 'release.json').read_bytes())
    old = manifest['sha256']
    pending = hashes.keys() - old.keys()
    verify(directory, tag, commit, [a for a in assets if a['name'] not in pending])
    signature(manifest, public)
    published = {a['name']: a['digest'] for a in assets}
    for name, value in hashes.items():
        if name in published and published[name] != 'sha256:' + value:
            raise ValueError(f'Refusing to replace {name}')
    old.update(hashes)
    manifest.pop('update_signature', None)
    return manifest


def gh(*args):
    return subprocess.check_output(['gh', *args], text=True).strip()


def snapshot(tag, commit):
    repo = os.environ['GH_REPO']
    if gh('api', f'repos/{repo}/commits/{tag}', '--jq', '.sha') != commit:
        raise ValueError('Tag has moved')
    release = json.loads(gh('release', 'view', tag, '--json', 'databaseId,isDraft,tagName,assets'))
    if release['isDraft'] or release['tagName'] != tag:
        raise ValueError('Expected published release')
    return {'id': release['databaseId'], 'assets': sorted(
        ({'name': a['name'], 'digest': a['digest']} for a in release['assets']), key=lambda a: a['name'])}


def main(mode):
    tag, commit = os.environ['GITHUB_REF_NAME'], os.environ['GITHUB_SHA']
    if not re.fullmatch(r'v\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?', tag):
        raise ValueError('Expected a version tag')
    public = os.environ.get('UNUM_UPDATE_PUBLIC_KEY', '')
    files = collect(Path('incoming'), tag[1:], os.environ['PLATFORM'])
    hashes = {name: digest(path) for name, path in files.items()}
    state = snapshot(tag, commit)
    previous, assets = Path('previous'), Path('assets')
    if mode == 'prepare':
        gh('release', 'download', tag, '-p', INDEX[0], '-p', INDEX[1], '-D', str(previous))
        Path('snapshot.json').write_text(json.dumps(state))
    elif mode != 'publish' or state != json.loads(Path('snapshot.json').read_text()):
        raise ValueError('Release changed during signing')
    manifest = merge(previous, tag, commit, state['assets'], hashes, public)
    if mode == 'prepare':
        assets.mkdir()
        path = assets / 'release.json'
        path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + '\n')
        sums = {**manifest['sha256'], path.name: digest(path)}
        (assets / 'SHA256SUMS').write_text(''.join(f'{d}  {n}\n' for n, d in sums.items()))
        return
    signed = json.loads((assets / 'release.json').read_bytes())
    signature(signed, public)
    signed.pop('update_signature', None)
    if signed != manifest:
        raise ValueError('Unexpected signed index')
    current = {a['name']: a['digest'] for a in state['assets']}
    indexes = {name: assets / name for name in INDEX}
    desired = {**current, **{n: 'sha256:' + h for n, h in hashes.items()},
               **{n: 'sha256:' + digest(p) for n, p in indexes.items()}}
    verify(assets, tag, commit, [dict(name=n, digest=d) for n, d in desired.items()])
    missing = [str(p) for n, p in files.items() if n not in current]
    if missing:
        gh('release', 'upload', tag, *missing)
        uploaded = snapshot(tag, commit)
        if uploaded['id'] != state['id'] or {a['name']: a['digest'] for a in uploaded['assets']} != {**desired, **current}:
            raise ValueError('Unexpected uploaded asset digest')
    for name, path in indexes.items():
        if current[name] != desired[name]:
            gh('release', 'upload', tag, str(path), '--clobber')
    verify(assets, tag, commit, snapshot(tag, commit)['assets'])


if __name__ == '__main__':
    main(sys.argv[1])
