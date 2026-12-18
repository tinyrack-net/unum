"""Validate Unum's shared release version and emit GitHub Actions outputs."""
import os
import re
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def match(path, pattern):
    result = re.search(pattern, (ROOT / path).read_text(), re.MULTILINE)
    if not result:
        raise SystemExit(f"Missing or invalid version in {path}")
    return result.groups()


version = tomllib.loads((ROOT / 'Cargo.toml').read_text())['workspace']['package']['version']
app, build = match('app/pubspec.yaml', r'^version: (\d+\.\d+\.\d+(?:-[\w.-]+)?)\+([1-9]\d*)$')
flutter, = match('deploy/Dockerfile', r'^ARG FLUTTER_VERSION=(\d+\.\d+\.\d+)$')
if app != version:
    raise SystemExit(f'Flutter {app} does not match Cargo {version}')
ref = os.environ.get('GITHUB_REF', '')
if ref.startswith('refs/tags/') and ref != f'refs/tags/v{version}':
    raise SystemExit(f'Expected tag v{version}, got {ref}')
print(f'version={version}\nbuild={build}\nflutter={flutter}')
