"""Advance a stable workspace once, and only from the published version."""
import re
import sys
import tomllib
from pathlib import Path


def advance(root, tag):
    if not re.fullmatch(r'v[0-9]+\.[0-9]+\.[0-9]+', tag):
        raise ValueError('Expected a stable vX.Y.Z tag')
    cargo = root / 'Cargo.toml'
    app = root / 'app/pubspec.yaml'
    manifest = cargo.read_text()
    pubspec = app.read_text()
    current = tomllib.loads(manifest)['workspace']['package']['version']
    match = re.search(r'^version: (\S+)\+([1-9][0-9]*)$', pubspec, re.MULTILINE)
    if not match or match[1] != current:
        raise ValueError('Cargo and Flutter versions must agree')
    if tag != 'v' + current:
        return None
    prefix, patch = current.rsplit('.', 1)
    version = f'{prefix}.{int(patch) + 1}'
    build = int(match[2]) + 1
    if build > 2100000000:
        raise ValueError('Android versionCode exhausted')
    old = f'version = "{current}"'
    if manifest.splitlines().count(old) != 1:
        raise ValueError('Ambiguous workspace version')
    cargo.write_text(manifest.replace(old, f'version = "{version}"', 1))
    app.write_text(pubspec[:match.start()] + f'version: {version}+{build}' + pubspec[match.end():])
    return f'{version}+{build}'


if __name__ == '__main__':
    print(advance(Path.cwd(), sys.argv[1]) or '')
