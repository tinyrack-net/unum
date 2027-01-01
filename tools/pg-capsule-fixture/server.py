#!/usr/bin/env python3
"""Smoke-test a local unum-server against three fresh PostgreSQL 18.7 stores.

python3 -B server.py --root /path/to/root/usr --server /path/to/unum-server
Optionally append -- command [args ...] for a trusted test. It receives BASE_URL
and CORE_SETUP_CODE; never print the latter. Private state is retained on exit.
"""

import argparse
from contextlib import contextmanager
import http.client
import json
import os
from pathlib import Path
import pwd
import re
import resource
import secrets
import signal
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from fixture import ADMIN, PORT, execute

STORES = ('core', 'hub', 'vault')
BROKER = Path(__file__).resolve().parents[2] / 'crates/core/src/runtime/pg_store/broker.sql'


def bootstrap(directory):
    for name in STORES:
        execute(directory, 'postgres', f'CREATE DATABASE {name}')
        execute(directory, name, f'''
            CREATE ROLE {name} LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE
                NOREPLICATION NOBYPASSRLS;
            REVOKE ALL ON DATABASE {name} FROM PUBLIC;
            REVOKE ALL ON SCHEMA public FROM PUBLIC;
            ALTER SCHEMA public OWNER TO {name};
            GRANT CONNECT ON DATABASE {name} TO {name};
        ''')
    execute(directory, 'core', 'GRANT CREATE, TEMP ON DATABASE core TO core')
    execute(directory, 'core', BROKER.read_text(encoding='utf-8'))
    execute(directory, 'core', f'ALTER ROLE {ADMIN} NOLOGIN')


@contextmanager
def cluster(base, root, env):
    binaries = root / 'lib/postgresql/18/bin'
    pg_env = dict(env, LD_LIBRARY_PATH=str(root / 'lib/x86_64-linux-gnu'))
    version = subprocess.check_output([binaries / 'postgres', '--version'], env=pg_env, text=True)
    if not version.split()[2].startswith('18.'):
        raise RuntimeError('PostgreSQL 18 required')
    data = base / 'pg'
    directory = base / 's'
    directory.mkdir(mode=0o700)

    def pg(tool, *args):
        subprocess.run([binaries / tool, '-D', data, *args], env=pg_env, cwd=base,
                       check=True, stdout=subprocess.DEVNULL)

    pg('initdb', '-U', ADMIN, '--auth-local=peer', '--auth-host=reject',
       '--locale=C', '-E', 'UTF8', '-L', root / 'share/postgresql/18')
    user = pwd.getpwuid(os.geteuid()).pw_name.replace('"', '""')
    managed = '/^uc_[0-9a-f]{32}_[rwm]$'
    (data / 'pg_ident.conf').write_text(''.join(
        f'fixture "{user}" {role}\n' for role in (ADMIN, *STORES, managed)))
    (data / 'pg_hba.conf').write_text(
        f"local postgres,{','.join(STORES)} {ADMIN} peer map=fixture\n"
        f'local core {managed} peer map=fixture\n'
        + ''.join(f'local {name} {name} peer map=fixture\n' for name in STORES))
    with (data / 'postgresql.conf').open('a') as config:
        config.write(f"\nlisten_addresses=''\nunix_socket_directories='{directory}'\n"
                     f'unix_socket_permissions=0700\nport={PORT}\njit=off\n'
                     'log_min_error_statement=panic\nlog_parameter_max_length_on_error=0\n')
    pid = data / 'postmaster.pid'
    try:
        pg('pg_ctl', '-w', '-l', base / 'pg.log', 'start')
        bootstrap(directory)
        print(f'PG {version.split()[2]}: peer-only core/hub/vault, broker installed, DBA login disabled', flush=True)
        yield directory
    finally:
        if pid.exists():
            pg('pg_ctl', '-m', 'fast', '-w', 'stop')
        if pid.exists() or (directory / f'.s.PGSQL.{PORT}').exists():
            raise RuntimeError('PostgreSQL shutdown not confirmed')
        print('PostgreSQL stopped', flush=True)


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
    for name in STORES:
        execute(directory, name, '''
            DO $$ BEGIN
              IF current_database() <> current_user OR NOT EXISTS
                (SELECT FROM public._sqlx_migrations WHERE success)
                OR EXISTS (SELECT FROM public._sqlx_migrations WHERE NOT success)
                OR (current_database()='core' AND to_regclass('public.unum_capsule_stores') IS NULL)
                OR EXISTS (SELECT FROM pg_database WHERE datname IN ('core','hub','vault')
                  AND datname <> current_database() AND has_database_privilege(datname,'CONNECT'))
              THEN RAISE EXCEPTION 'invalid fixture state'; END IF;
            END $$;
        ''', role=name)
    print('PASS: /healthz, fresh /api/status, three migration histories and DB isolation', flush=True)


def serve(server, base, directory, env, command):
    key = base / 'vault.key'
    key.write_bytes(secrets.token_bytes(32))
    key.chmod(0o400)
    setup = secrets.token_hex(16).upper()
    config = dict(env, CORE_LISTEN='127.0.0.1:0', CORE_SETUP_CODE=setup,
                  VAULT_KEY_FILE=str(key), LLM_BASE_URL='http://127.0.0.1:1/v1',
                  RUST_LOG='unum_server=info')
    for name, var in zip(STORES, ('DATABASE_URL', 'HUB_DATABASE_URL', 'VAULT_DATABASE_URL')):
        config[var] = f'postgres://{name}@localhost:{PORT}/{name}?host={directory}&sslmode=disable'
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
