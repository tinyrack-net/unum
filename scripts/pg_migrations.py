"""SQLx histories for empty, disposable PostgreSQL fixtures."""
import hashlib
from pathlib import Path

CRATES = Path(__file__).resolve().parents[1] / 'crates'
SCHEMAS = {'public': 'core', 'unum_hub': 'env-hub', 'unum_vault': 'vault'}


def migrations(schema):
    directory = CRATES / SCHEMAS[schema] / 'migrations'
    paths = sorted(directory.glob('*.sql'), key=lambda path: int(path.stem.split('_')[0]))
    if not paths or paths[0].name != '0001_baseline.sql':
        raise ValueError(f'Missing baseline in {directory}')
    for path in paths:
        version, name = path.stem.split('_', 1)
        sql = path.read_bytes()
        yield int(version), name.replace('_', ' '), sql.decode(), hashlib.sha384(sql).digest()


def migrate(db):
    for schema in SCHEMAS:
        with db.transaction():
            if schema != 'public':
                db.execute(f'CREATE SCHEMA {schema}')
            db.execute(f'SET LOCAL search_path TO {schema}')
            db.execute(f"""CREATE TABLE {schema}._sqlx_migrations (
                version BIGINT PRIMARY KEY, description TEXT NOT NULL,
                installed_on TIMESTAMPTZ NOT NULL DEFAULT now(),
                success BOOLEAN NOT NULL, checksum BYTEA NOT NULL, execution_time BIGINT NOT NULL)""")
            for version, name, sql, checksum in migrations(schema):
                db.execute(sql)
                db.execute(f'INSERT INTO {schema}._sqlx_migrations(version,description,success,checksum,execution_time) '
                           'VALUES (%s,%s,true,%s,0)', (version, name, checksum))
