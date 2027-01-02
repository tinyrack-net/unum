"""Enforce append-only SQLx histories against an explicit prior Git revision.

Run from the repository root: python scripts/check_migrations.py --base <revision>
The candidate is the working tree, including untracked migrations. No database,
index writes, network access or fixture code is required.
"""
import argparse
import hashlib
from io import BytesIO
import json
import os
from pathlib import Path
import re
import subprocess


ROOT = Path(__file__).resolve().parents[1]
SCHEMAS = {'public': 'core', 'unum_hub': 'env-hub', 'unum_vault': 'vault'}
DIRECTORIES = tuple(f'crates/{crate}/migrations' for crate in SCHEMAS.values())
# The only approved replacement of the old postgres/ histories.
PRE_BASELINE = 'd5bf38147751c2e713e60506c000d94b45c605f9'
VERSION_BUMP = 'a64181748c7bc5050890bf5cbfa693152c193ab3'
BASELINE = '0001_baseline.sql'


def git(*args, data=None):
    return subprocess.check_output(
        ['git', '--no-replace-objects', *args], cwd=ROOT, input=data,
        env=dict(os.environ, GIT_NO_LAZY_FETCH='1'),
    )


def previous(base):
    commit = git('rev-parse', '--verify', '--end-of-options', base + '^{commit}').decode().strip()
    if commit == PRE_BASELINE:
        return None
    if commit == VERSION_BUMP:
        # The release bot advanced the manifests before the baseline landed.
        git('diff', '--exit-code', '--quiet', PRE_BASELINE, commit, '--', *DIRECTORIES, 'crates/core/compat')
        return None
    # Read committed bytes directly. A checkout filter or line-ending change
    # must not conceal a different SQLx checksum on the runner.
    entries = git('ls-tree', '-rz', commit, '--', *DIRECTORIES)
    blobs = {}
    for entry in entries.split(b'\0'):
        if not entry:
            continue
        metadata, path = entry.split(b'\t', 1)
        mode, kind, oid = metadata.split()
        if kind != b'blob' or mode not in (b'100644', b'100755'):
            raise ValueError(f'Not a regular migration: {path!r}')
        blobs[path.decode()] = oid
    if not blobs:
        raise ValueError(f'No migration history at {commit}')
    batch = BytesIO(git('cat-file', '--batch', data=b'\n'.join(blobs.values()) + b'\n'))
    files = {}
    for path, oid in blobs.items():
        actual, kind, size = batch.readline().split()
        files[path] = batch.read(int(size))
        if actual != oid or kind != b'blob' or batch.read(1) != b'\n':
            raise ValueError(f'Cannot read migration: {path}')
    return files


def candidate():
    files = {}
    for directory in DIRECTORIES:
        root = ROOT / directory
        if root.is_symlink() or not root.is_dir():
            raise ValueError(f'Missing or linked migration directory: {directory}')
        for path in root.iterdir():
            # Git does not track empty directories left by the initial move.
            if not path.is_symlink() and path.is_dir() and not any(path.iterdir()):
                continue
            if path.is_symlink() or not path.is_file():
                raise ValueError(f'Expected a regular migration file: {path}')
            files[f'{directory}/{path.name}'] = path.read_bytes()
    return files


def versions(files, directory):
    if f'{directory}/{BASELINE}' not in files:
        raise ValueError(f'Missing {directory}/{BASELINE}')
    result = {}
    for path in files:
        if not path.startswith(directory + '/'):
            continue
        name = path.removeprefix(directory + '/')
        match = re.fullmatch(r'([0-9]+)_([A-Za-z0-9_]+)\.sql', name)
        if not match:
            raise ValueError(f'Expected a forward-only <version>_<description>.sql: {path}')
        version = int(match[1])
        if not 1 <= version < 2**63 or version in result:
            raise ValueError(f'Invalid or duplicate SQLx version: {path}')
        result[version] = path
    return result


def check_transition(files, contract):
    # SQLx hashes raw bytes, including CRLF and the final newline. Match exactly
    # the three ledger entries the offline tool would install, not just names.
    expected = {
        schema: [[1, 'baseline', hashlib.sha384(files[f'crates/{crate}/migrations/{BASELINE}']).hexdigest(), True]]
        for schema, crate in SCHEMAS.items()
    }
    if (not isinstance(contract, dict) or contract.get('revision') != PRE_BASELINE
            or contract.get('target') != expected):
        raise ValueError('Baseline SQL bytes or revision differ from tools/rebaseline/contract.json')


def check(old, new):
    for directory in DIRECTORIES:
        current = versions(new, directory)
        if old is None:
            continue
        prior = versions(old, directory)
        for path in prior.values():
            if new.get(path) != old[path]:
                raise ValueError(f'Immutable migration changed, removed or renamed: {path}')
        last = max(prior)
        for version in current.keys() - prior.keys():
            if version <= last:
                raise ValueError(f'Migration must follow version {last}: {current[version]}')

    if old is None:
        check_transition(new, json.loads((ROOT / 'tools/rebaseline/contract.json').read_bytes()))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--base', required=True)
    args = parser.parse_args()
    try:
        check(previous(args.base), candidate())
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        raise SystemExit(f'SQLx history check failed against {args.base}: {exc}') from exc
    print(f'SQLx histories are forward-only relative to {args.base}')
