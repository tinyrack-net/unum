#!/usr/bin/env python3
"""Start a fresh test-only PostgreSQL cluster, run one suite, then stop it."""
import argparse, os, subprocess, sys, tempfile, resource
from pathlib import Path
from pg_cluster import PORT, cluster


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, required=True, help='PostgreSQL 18 usr tree')
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if len(args.command) < 2 or args.command[0] != '--':
        parser.error('expected -- command')
    original_mask = os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    base = Path(tempfile.mkdtemp(prefix='unum-workspace-', dir='/tmp'))
    print('Private workspace:', base, flush=True)
    root = args.root.resolve(strict=True)
    parent = Path(os.environ.get('UNUM_TEST_DATA_PARENT', str(Path.cwd() / 'target'))).resolve()
    parent.mkdir(parents=True, exist_ok=True)
    store = Path(tempfile.mkdtemp(prefix='unum-pg-suite-', dir=parent))
    print('Retaining data:', store, flush=True)
    env = dict(HOME=str(base), LANG='C.UTF-8', PATH='/usr/bin:/bin')
    with cluster(base, root, env, store=store) as directory:
        child = {k: v for k, v in os.environ.items()
                 if not k.startswith(('PG', 'UNUM_TEST_')) and not k.endswith(('_DATABASE_URL', '_TEST_DB'))
                 and k != 'DATABASE_URL'}
        child.update(UNUM_TEST_PG_ROOT=str(root), RUST_TEST_THREADS='4', RUST_MIN_STACK='16777216',
                     UNUM_TEST_CLUSTER_URL=f'postgres://unum_test@localhost:{PORT}/unum_test?host={directory}&sslmode=disable')
        return subprocess.run(args.command[1:], env=child, umask=original_mask).returncode


if __name__ == '__main__':
    sys.exit(main())
