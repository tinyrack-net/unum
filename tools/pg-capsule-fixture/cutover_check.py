#!/usr/bin/env python3
"""Rehearse a synthetic, offline three-to-one cutover. Never accepts a DSN.

Linux: python3 -B tools/pg-capsule-fixture/cutover_check.py --root <pg18-usr>
[--server <new unum-server>]. Requires PG18 clients, git and cryptography>=45.
Every run retains a new private cluster, archives and logs under /tmp.
"""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import resource
import secrets
import signal
import subprocess
import tarfile
import tempfile
import time
from urllib.request import build_opener, ProxyHandler, Request
from uuid import uuid4

from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.argon2 import Argon2id

from pg_cluster import PORT, cluster
from server import ready

REPO = Path(__file__).resolve().parents[2]
# source database, repository crate, last published migration, target schema
STORES = [('core', 'core', 65, 'public'), ('hub', 'env-hub', 3, 'unum_hub'),
          ('vault', 'vault', 7, 'unum_vault')]
OWNER = '00000000-0000-4000-8000-000000000001'
TARGET = 'cutover'


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def published():
    git = ['git']
    # A Windows linked worktree's .git pointer is not a Linux path.
    pointer = REPO / '.git'
    if pointer.is_file():
        mapped = re.fullmatch(r'gitdir: ([A-Za-z]):/(.+)', pointer.read_text().strip())
        if mapped:
            git += [f'--git-dir=/mnt/{mapped[1].lower()}/{mapped[2]}', f'--work-tree={REPO}']
    revision = subprocess.check_output([*git, 'rev-parse', 'HEAD'], cwd=REPO, text=True).strip()
    paths = [f'crates/{crate}/migrations/postgres' for _, crate, _, _ in STORES]
    raw = subprocess.check_output([*git, 'archive', revision, *paths,
                                   'crates/core/compat/postgres_before_33.sql'], cwd=REPO)
    print('Source HEAD:', revision, flush=True)
    with tarfile.open(fileobj=io.BytesIO(raw)) as archive:
        return {m.name: archive.extractfile(m).read() for m in archive if m.isfile()}


def migrations(files, crate, limit):
    prefix = f'crates/{crate}/migrations/postgres/'
    parts = ['''CREATE TABLE public._sqlx_migrations (
        version BIGINT PRIMARY KEY, description TEXT NOT NULL,
        installed_on TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
        success BOOLEAN NOT NULL, checksum BYTEA NOT NULL, execution_time BIGINT NOT NULL);''']
    ledger = []
    for path, sql in sorted(files.items()):
        if not path.startswith(prefix) or not path.endswith('.sql'):
            continue
        version, name = Path(path).stem.split('_', 1)
        n = int(version)
        if n > limit:
            continue
        if crate == 'core' and n == 33:
            parts.append(files['crates/core/compat/postgres_before_33.sql'].decode() + ';')
        digest = hashlib.sha384(sql).hexdigest()
        desc = name.replace('_', ' ').replace("'", "''")
        parts += [sql.decode(), f"INSERT INTO public._sqlx_migrations(version,description,success,checksum,execution_time) VALUES ({n},'{desc}',true,decode('{digest}','hex'),0);"]
        ledger.append(f'{n}:{digest}')
    require([int(row.split(':')[0]) for row in ledger] == list(range(1, limit+1)), 'incomplete HEAD migrations')
    return '\n'.join(parts), ledger


def synthetic(base):
    chat, secret = str(uuid4()), str(uuid4())
    session = secrets.token_hex(32)
    token = secrets.token_hex(32)
    key = secrets.token_bytes(32)
    (base / 'vault.key').write_bytes(key)
    (base / 'vault.key').chmod(0o400)

    def seal(value, aad):
        nonce = secrets.token_bytes(12)
        return (b'\x01' + nonce + AESGCM(key).encrypt(nonce, value, aad)).hex()

    blob = seal(json.dumps({'token': secrets.token_hex(16)}).encode(),
                f'unum-vault/v1/{secret}/api_token'.encode())
    password_hash = Argon2id(salt=secrets.token_bytes(16), length=32, iterations=2, lanes=1,
                             memory_cost=19456).derive_phc_encoded(secrets.token_bytes(32))
    now = int(time.time())
    return session, chat, secret, {
        'core': f"""UPDATE accounts SET password_hash='{password_hash}' WHERE id='{OWNER}';
            INSERT INTO settings VALUES ('{OWNER}','setup_completed','true');
            INSERT INTO sessions VALUES ('{uuid4()}','{OWNER}','synthetic',
                '{hashlib.sha256(session.encode()).hexdigest()}',{now},{now},NULL);
            INSERT INTO conversations(id,owner_id,title,created_at,updated_at)
            VALUES ('{chat}','{OWNER}','Synthetic cutover',{now},{now});""",
        'hub': f"""INSERT INTO environments VALUES ('{OWNER}','offline-test','{token}',
            '{{"enabled":false,"name":"offline-test","token":"{token}"}}');""",
        'vault': f"""INSERT INTO secrets(id,owner_id,kind,name,fields,sealed,created_at,updated_at)
            VALUES ('{secret}','{OWNER}','api_token','synthetic','["token"]',decode('{blob}','hex'),{now},{now});
            INSERT INTO secret_origins VALUES ('{secret}',0,'https://synthetic.invalid');
            INSERT INTO secret_uses(secret_id,purpose,target,at,owner_id)
            VALUES ('{secret}','synthetic','offline',{now},'{OWNER}');"""}


class Lab:
    def __init__(self, base, directory, env, client):
        self.base, self.directory, self.env, self.client = base, directory, env, client

    def run(self, tool, db, *args, sql='', role='unum'):
        # All connections are pinned to this invocation's private peer socket.
        cmd = [self.client / tool, '-h', self.directory, '-p', str(PORT), '-U', role, '-w', '-d', db, *args]
        with (self.base / 'client.log').open('ab') as log:
            result = subprocess.run(cmd, cwd=self.base, env=self.env, input=sql.encode(),
                                    stdout=subprocess.PIPE, stderr=log, timeout=120)
        require(result.returncode == 0, f'{tool} failed on {db}; inspect private client.log')
        return result.stdout.decode().splitlines()

    def sql(self, db, sql, role='unum'):
        return self.run('psql', db, '-XqAt', '-v', 'ON_ERROR_STOP=1', sql=sql, role=role)

    def create(self, name, template='template0'):
        self.sql('unum_test', f'CREATE DATABASE {name} OWNER unum TEMPLATE {template};', 'unum_test')

    def ledger(self, db, schema):
        return self.sql(db, f"SELECT version||':'||encode(checksum,'hex') FROM {schema}._sqlx_migrations WHERE success ORDER BY version;")

    def snapshot(self, db, schema):
        # Sequence log_cnt is internal WAL bookkeeping, not part of logical sequence state.
        rows = self.sql(db, rf"""SELECT format(
            CASE WHEN relkind='S' THEN
              'SELECT %L, 1, last_value::text || '':'' || is_called::text FROM %I.%I'
            ELSE
              'SELECT %L, count(*), encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t))::text,''[]''),''UTF8'')),''hex'') FROM %I.%I t'
            END,
            relname, '{schema}', relname) FROM pg_class
            WHERE relnamespace='{schema}'::regnamespace AND relkind IN ('r','S') ORDER BY relname
            \gexec
        """)
        require(rows, 'empty snapshot')
        return {name: (int(count), digest) for name, count, digest in (r.split('|') for r in rows)}

    def restore(self, source, schema):
        dump_db = source
        if schema != 'public':
            # No search/replace on dumps. Rename only on an offline physical clone.
            dump_db = 'stage_' + source
            self.create(dump_db, source)
            self.sql(dump_db, f'ALTER SCHEMA public RENAME TO {schema};')
        archive = self.base / (source + '.dump')
        self.run('pg_dump', dump_db, '-Fc', '--no-acl', '-f', archive)
        self.run('pg_restore', TARGET, '--single-transaction', '--no-owner', '--no-acl', archive)


def smoke(lab, binary, ids, attempt):
    session, chat, secret = ids
    work = lab.base / f'server-{attempt}'
    work.mkdir()
    log = work / 'startup.log'
    env = dict(lab.env, HOME=str(work), TMPDIR=str(work), CORE_LISTEN='127.0.0.1:0',
               CORE_DATA_DIR=str(work / 'data'), VAULT_KEY_FILE=str(lab.base / 'vault.key'),
               DATABASE_URL=f'postgres://unum@localhost:{PORT}/{TARGET}?host={lab.directory}&sslmode=disable',
               BROWSER_BACKEND='disabled', LLM_BASE_URL='http://127.0.0.1:1/v1', RUST_LOG='unum_server=info')
    with log.open('xb') as out:
        proc = subprocess.Popen([binary], env=env, cwd=work, stdin=subprocess.DEVNULL,
                                stdout=out, stderr=subprocess.STDOUT)
        try:
            port = ready(proc, log)
            opener = build_opener(ProxyHandler({}))

            def api(path):
                req = Request(f'http://127.0.0.1:{port}/api/{path}', headers={'Authorization': 'Bearer '+session})
                with opener.open(req, timeout=10) as response:
                    return json.load(response)

            require(api('me')['id'] == OWNER, 'account/session changed')
            require(chat in [item['id'] for item in api('conversations')], 'chat missing')
            require('offline-test' in [item['name'] for item in api('envs')], 'environment missing')
            require(secret in [item['id'] for item in api('vault/secrets')], 'secret missing')
        finally:
            if proc.poll() is None:
                proc.terminate()
                require(proc.wait(timeout=30) == 0, 'server shutdown failed; inspect private startup.log')


def rehearse(lab, files, binary):
    session, chat, secret, seeds = synthetic(lab.base)
    baseline, ledgers = {}, {}
    for db, crate, limit, _ in STORES:
        lab.create(db)
        sql, ledgers[db] = migrations(files, crate, limit)
        lab.sql(db, 'BEGIN;\n' + sql + '\n' + seeds[db] + '\nCOMMIT;')
        require(lab.ledger(db, 'public') == ledgers[db], f'{db} source ledger mismatch')
        baseline[db] = lab.snapshot(db, 'public')
    print('Seeded HEAD migrations and synthetic records; source databases now frozen.', flush=True)
    lab.create(TARGET)
    require(lab.sql(TARGET, "SELECT NOT (rolsuper OR rolcreatedb OR rolcreaterole) AND datdba=oid_role FROM pg_database CROSS JOIN (SELECT oid oid_role,rolsuper,rolcreatedb,rolcreaterole FROM pg_roles WHERE rolname=current_user) r WHERE datname=current_database()") == ['t'], 'ordinary owner required')
    for db, _, limit, schema in STORES:
        lab.restore(db, schema)
        require(lab.snapshot(TARGET, schema) == baseline[db], f'{db} table/sequence mismatch')
        require(lab.ledger(TARGET, schema) == ledgers[db], f'{db} restored ledger mismatch')
        print(f'PASS {db} -> {schema}: {len(baseline[db])} relations, {limit} SHA-384 checksums', flush=True)
    if binary:
        for attempt in (1, 2):
            smoke(lab, binary, (session, chat, secret), attempt)
            for db, _, limit, schema in STORES:
                expected = ledgers[db].copy()
                for n in {'core': (66, 67), 'hub': (), 'vault': (8,)}[db]:
                    path, = (REPO / 'crates' / db / 'migrations/postgres').glob(f'{n:04}_*.sql')
                    expected.append(f'{n}:{hashlib.sha384(path.read_bytes()).hexdigest()}')
                require(lab.ledger(TARGET, schema) == expected, f'{db} post-start ledger mismatch')
                if db != 'core':
                    actual = lab.snapshot(TARGET, schema)
                    for table, value in baseline[db].items():
                        if table == '_sqlx_migrations':
                            continue
                        require(actual.get(table) == value, f'{schema}.{table} changed')
            print(f'PASS startup {attempt}: session, chat, environment, Vault, ledgers 67/3/8', flush=True)
    else:
        print('Server upgrade NOT RUN (supply --server).')
    for db, *_ in STORES:
        require(lab.snapshot(db, 'public') == baseline[db], f'{db} source changed')
    print('PASS three original databases retained and unchanged', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, required=True)
    parser.add_argument('--server', type=Path)
    args = parser.parse_args()
    root = args.root.resolve(strict=True)
    binary = args.server.resolve(strict=True) if args.server else None
    client = root / 'lib/postgresql/18/bin'
    if not (client / 'pg_dump').exists():
        client = Path('/usr/lib/postgresql/18/bin')
    for tool in ('psql', 'pg_dump', 'pg_restore'):
        require(b' 18.' in subprocess.check_output([client / tool, '--version']), 'PG18 clients required')
    files = published()
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    base = Path(tempfile.mkdtemp(prefix='unum-cutover-', dir='/tmp'))
    print('Private fixture retained:', base, flush=True)
    env = dict(HOME=str(base), TMPDIR=str(base), PATH='/usr/bin:/bin', LANG='C.UTF-8')
    start = time.monotonic()
    with cluster(base, root, env, store=base) as directory:
        rehearse(Lab(base, directory, env, client), files, binary)
    print(f'Elapsed including PG startup/shutdown: {time.monotonic()-start:.2f}s')


if __name__ == '__main__':
    main()
