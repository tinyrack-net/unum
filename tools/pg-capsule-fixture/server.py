#!/usr/bin/env python3
"""Smoke-test a local unum-server against one fresh PostgreSQL 18 database.

python3 -B server.py --root /path/to/root/usr --server /path/to/unum-server
Optionally append -- command [args ...] for a trusted test. It receives BASE_URL
and CORE_SETUP_CODE; never print the latter. Private state is retained on exit.
"""

import argparse
import http.client
import json
import os
from pathlib import Path
import re
import resource
import secrets
import signal
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from pg_cluster import cluster, database_url, execute


def ready(process, log):
    deadline = time.monotonic() + 90
    with log.open('rb') as stream:
        while time.monotonic() < deadline:
            if process.poll() is not None:
                raise RuntimeError('unum-server exited before readiness; inspect private log locally')
            line = stream.readline()
            if not line:
                time.sleep(0.1)
                continue
            if b'unum-server listening' in line:
                address = re.search(rb'127\.0\.0\.1:(\d+)', line)
                if address:
                    return int(address[1])
    raise TimeoutError('unum-server readiness timeout')


def check(port, directory):
    for path in ('/healthz', '/api/status'):
        conn = http.client.HTTPConnection('127.0.0.1', port, timeout=10)
        try:
            conn.request('GET', path)
            response = conn.getresponse()
            body = response.read()
            if response.status != 200 or not (body == b'ok' if path == '/healthz'
                                               else json.loads(body)['configured'] is False):
                raise RuntimeError(f'unexpected response from {path}')
        finally:
            conn.close()
    for schema in ('public', 'unum_hub', 'unum_vault'):
        execute(directory, 'unum', f"""
            DO $$ BEGIN
              IF NOT EXISTS (SELECT FROM pg_database d JOIN pg_roles r ON d.datdba=r.oid
                   WHERE d.datname=current_database() AND r.rolname=current_user
                   AND NOT r.rolsuper AND NOT r.rolcreatedb AND NOT r.rolcreaterole)
                OR NOT EXISTS (SELECT FROM {schema}._sqlx_migrations WHERE success)
                OR EXISTS (SELECT FROM {schema}._sqlx_migrations WHERE NOT success)
              THEN RAISE EXCEPTION 'invalid fixture state'; END IF;
            END $$;
        """, role='unum')
    execute(directory, 'unum', """
        DO $$ BEGIN
          IF to_regclass('public.runtime_resource_history') IS NULL
            OR to_regclass('public.capsule_projects') IS NULL
            OR to_regclass('public.capsule_imports') IS NOT NULL
            OR to_regclass('public.capsule_refreshes') IS NOT NULL
            OR EXISTS (SELECT FROM information_schema.columns
              WHERE table_schema='public' AND table_name='capsule_projects'
              AND column_name IN ('storage', 'generation', 'db_image', 'feed_state'))
          THEN RAISE EXCEPTION 'expected resource history and stateless capsules'; END IF;
        END $$;
    """, role='unum')
    print('PASS: /healthz, fresh /api/status, three migration histories in one database', flush=True)


def serve(server, base, directory, env, command):
    key = base / 'vault.key'
    key.write_bytes(secrets.token_bytes(32))
    key.chmod(0o400)
    setup = secrets.token_hex(16).upper()
    config = dict(env, CORE_LISTEN='127.0.0.1:0', CORE_SETUP_CODE=setup,
                  VAULT_KEY_FILE=str(key), LLM_BASE_URL='http://127.0.0.1:1/v1',
                  RUST_LOG='unum_server=info')
    config['DATABASE_URL'] = database_url(directory)
    log = base / 'server.log'
    with log.open('xb') as out:
        process = subprocess.Popen([server], cwd=base, env=config, stdin=subprocess.DEVNULL,
                                   stdout=out, stderr=subprocess.STDOUT)
        try:
            port = ready(process, log)
            check(port, directory)
            if command:
                test = dict(env, BASE_URL=f'http://127.0.0.1:{port}', CORE_SETUP_CODE=setup)
                subprocess.run(command, env=test, check=True)
            if process.poll() is not None:
                raise RuntimeError('unexpected server exit')
        finally:
            if process.poll() is None:
                process.terminate()
            process.wait(timeout=30)
            print('unum-server stopped', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, required=True)
    parser.add_argument('--server', type=Path, required=True)
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.command and (args.command[0] != '--' or len(args.command) < 2):
        parser.error('expected -- command [args ...]')
    root = args.root.resolve(strict=True)
    server = args.server.resolve(strict=True)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    os.umask(0o077)
    base = Path(tempfile.mkdtemp(prefix='unum-server-', dir='/tmp'))
    print(f'Retaining private fixture: {base}', flush=True)
    env = dict(PATH='/usr/bin:/bin', HOME=str(base), TMPDIR=str(base), LANG='C.UTF-8')
    with cluster(base, root, env) as directory:
        serve(server, base, directory, env, args.command[1:])


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    main()
