"""Seed the PostgreSQL schema and SQLx ledger in an empty, disposable test database."""
import hashlib
from pathlib import Path

CORE = Path(__file__).resolve().parents[1] / 'crates/core'


def migrate(db, until):
    db.execute("""CREATE TABLE public._sqlx_migrations (
        version BIGINT PRIMARY KEY, description TEXT NOT NULL,
        installed_on TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
        success BOOLEAN NOT NULL, checksum BYTEA NOT NULL, execution_time BIGINT NOT NULL)""")
    for path in sorted((CORE / 'migrations/postgres').glob('*.sql')):
        version, name = path.stem.split('_', 1)
        if int(version) > until:
            break
        sql = path.read_bytes()
        with db.transaction():
            if int(version) == 33:
                db.execute((CORE / 'compat/postgres_before_33.sql').read_text(encoding='utf-8'))
            # Track the actual portable SQL; existing deployments retain the published checksum.
            if int(version) == 34:
                sql = (CORE / 'compat/postgres_34_portable.sql').read_bytes()
            db.execute(sql.decode())
            db.execute('INSERT INTO public._sqlx_migrations(version,description,success,checksum,execution_time) '
                       'VALUES (%s,%s,true,%s,0)', (int(version), name.replace('_', ' '), hashlib.sha384(sql).digest()))
