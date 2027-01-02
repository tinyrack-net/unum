# /// script
# requires-python = ">=3.11"
# dependencies = ["psycopg[binary]==3.3.11"]
# ///
"""Offline baseline transition. No application DB configuration is consulted."""

import argparse
import configparser
import functools
import hashlib
import json
import math
import os
import re
import secrets
import socket
import subprocess
import tempfile
from contextlib import contextmanager
from pathlib import Path
from uuid import UUID, uuid4

import psycopg

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
REV = "d5bf38147751c2e713e60506c000d94b45c605f9"
CRATES = {"public": "core", "unum_hub": "env-hub", "unum_vault": "vault"}
HISTORY = """CREATE TABLE _sqlx_migrations (
 version BIGINT PRIMARY KEY, description TEXT NOT NULL,
 installed_on TIMESTAMPTZ NOT NULL DEFAULT now(), success BOOLEAN NOT NULL,
 checksum BYTEA NOT NULL, execution_time BIGINT NOT NULL);"""
PRIMARY = "00000000-0000-4000-8000-000000000001"
SEEDS = f"""
-- accounts_main creates the primary main conversation.
INSERT INTO public.accounts(id,email,display_name,role,status,is_primary)
VALUES ('{PRIMARY}','admin@localhost.invalid','Admin','admin','active',1);
INSERT INTO public.archive_retention VALUES ('{PRIMARY}',0);
INSERT INTO public.file_retention VALUES ('{PRIMARY}',0);
INSERT INTO public.scheduler_settings VALUES ('{PRIMARY}',1,'read_write');
INSERT INTO public.connect_identity(slot,state,sealed) VALUES (1,'fresh',''::bytea);
INSERT INTO public.connect_registration(slot,generation,sealed) VALUES (1,'',''::bytea);
INSERT INTO public.connect_settings(slot,enabled,remote_access_enabled,mobile_notifications_enabled,origin,policy,revision)
VALUES (1,0,0,0,NULL,0,0);
"""


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def path(schema):
    return ROOT / "crates" / CRATES[schema] / "migrations/0001_baseline.sql"


def sha(data):
    return hashlib.sha384(data).hexdigest()


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args], cwd=ROOT)


@functools.cache
def sources():
    paths = [f"crates/{c}/migrations" for c in CRATES.values()]
    entries = (
        git("ls-tree", "-rl", REV, *paths, "crates/core/compat").decode().splitlines()
    )
    blobs = [(line.split()[4], int(line.split()[3])) for line in entries]
    raw = git("show", *(f"{REV}:{name}" for name, _ in blobs))
    offset = 0
    result = {}
    for name, size in blobs:
        result[name] = raw[offset : offset + size].decode()
        offset += size
    require(offset == len(raw), "unexpected git show output")
    return result


def source(name):
    return sources()[name]


def plan(schema, fresh=True, portable=True):
    folder = f"crates/{CRATES[schema]}/migrations/postgres"
    files = git("ls-tree", "-r", "--name-only", REV, folder).decode().splitlines()
    for i, file in enumerate(files, 1):
        version, description = Path(file).stem.split("_", 1)
        require(int(version) == i, "unexpected legacy order")
        sql = source(file)
        if schema == "public":
            if i == 34 and portable:
                sql = source("crates/core/compat/postgres_34_portable.sql")
            elif fresh:
                if i in (13, *range(20, 29), 30, 31):
                    sql = "SELECT 1;"
                elif i in (32, 42):
                    suffix = "projects" if i == 32 else "owners"
                    sql = source(f"crates/core/compat/stateless_{suffix}.sql")
                elif i == 51:
                    sql = "ALTER TABLE capsule_projects ADD COLUMN refresh_digest TEXT NOT NULL DEFAULT '';"
        yield (i, description.replace("_", " "), sha(sql.encode())), sql


def install(db, plans):
    with db.transaction():
        for schema, migrations in plans.items():
            if schema != "public":
                db.execute(f"CREATE SCHEMA {schema}")
            db.execute(f"SET LOCAL search_path TO {schema}")
            db.execute(HISTORY)
            for (version, desc, checksum), sql in migrations:
                if schema == "public" and version == 33:
                    db.execute(source("crates/core/compat/postgres_before_33.sql"))
                db.execute(sql)
                db.execute(
                    "INSERT INTO _sqlx_migrations VALUES (%s,%s,DEFAULT,true,%s,0)",
                    (version, desc, bytes.fromhex(checksum)),
                )


def pg(tool, *args, data=None):
    return subprocess.run(
        [tool, *args], input=data, check=True, capture_output=True, timeout=90
    ).stdout


def require_pg_dump():
    # pg_dump 18.3 against 18.7 emits per-column pg_attver storage values
    # that change across restores. Never strip DDL to make hashes match.
    version = re.match(
        rb"pg_dump \(PostgreSQL\) 18\.(\d+)\b", pg("pg_dump", "--version")
    )
    require(version and int(version[1]) >= 7, "requires pg_dump 18.x >= 18.7")


def dump(*args):
    require_pg_dump()
    return pg("pg_dump", "-w", "--lock-wait-timeout=5s", "--encoding=UTF8", *args)


def schema_dump(*args):
    text = (
        dump("--schema-only", "--no-owner", "--no-privileges", *args)
        .decode()
        .replace("\r\n", "\n")
    )
    # Keep all object bodies intact; remove only the outer random delimiters and versions.
    text, n = re.subn(
        r"\\restrict (\w+)\n\n-- Dumped from database version [^\n]+\n-- Dumped by pg_dump version [^\n]+",
        "",
        text,
        count=1,
    )
    require(n == 1, "unexpected PG18 dump header")
    return re.sub(r"\\unrestrict \w+\s*\Z", "", text)


def generate(schema):
    ddl = schema_dump("-n", schema, "-T", schema + "._sqlx_migrations")
    # Keep the SQLx connection search path. Dump DDL is schema-qualified.
    ddl = re.sub(
        r"^(?:--[^\n]*|SET [^\n]+;|CREATE SCHEMA \w+;|COMMENT ON SCHEMA public IS [^\n]+;|SELECT pg_catalog.set_config\([^\n]+;)$",
        "",
        ddl,
        flags=re.MULTILINE,
    )
    ddl = re.sub(r"\n{3,}", "\n\n", ddl.strip())
    require(ddl.startswith("CREATE ") and "\\restrict" not in ddl, repr(ddl[:250]))
    return (
        "-- PostgreSQL 18; generated by tools/rebaseline from d5bf381.\n"
        + ddl
        + "\n"
        + (SEEDS if schema == "public" else "")
    ).encode()


def start_fixture(root):
    port = os.environ["PGPORT"]
    subprocess.run(
        [
            "pg_ctl",
            "-D",
            root / "data",
            "-l",
            root / "postgres.log",
            "-o",
            f"-h 127.0.0.1 -p {port}"
            + (" -c unix_socket_directories=''" if os.name == "posix" else ""),
            "-w",
            "start",
        ],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        stdin=subprocess.DEVNULL,
    )


@contextmanager
def sandbox():
    for key in list(os.environ):
        if key.startswith("PG"):
            del os.environ[key]
    root = Path(tempfile.mkdtemp(prefix="unum-rebaseline-"))
    print("Synthetic cluster:", root, flush=True)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = str(sock.getsockname()[1])
    os.environ.update(
        PGHOST="127.0.0.1",
        PGPORT=port,
        PGUSER="fixture",
        PGDATABASE="postgres",
        PGPASSWORD=secrets.token_urlsafe(32),
        PGPASSFILE=str(root / "absent"),
        PGSSLMODE="disable",
    )
    with tempfile.NamedTemporaryFile(dir=root, delete=False) as pw:
        pw.write((os.environ["PGPASSWORD"] + "\n").encode())
    try:
        pg(
            "initdb",
            "-D",
            root / "data",
            "-U",
            "fixture",
            "-A",
            "scram-sha-256",
            "--pwfile=" + pw.name,
            "--no-locale",
            "-E",
            "UTF8",
        )
    finally:
        Path(pw.name).unlink()
    start_fixture(root)
    try:
        with psycopg.connect(autocommit=True) as db:
            require(
                Path(db.execute("SHOW data_directory").fetchone()[0]).samefile(
                    root / "data"
                ),
                "wrong fixture",
            )
            db.execute(
                "CREATE ROLE owner LOGIN PASSWORD '" + os.environ["PGPASSWORD"] + "'"
            )
            for name in (
                "legacy",
                "baseline",
                "restored",
                "original",
                "original_restore",
                "repaired",
            ):
                db.execute(f"CREATE DATABASE {name} OWNER owner")
        os.environ["PGUSER"] = "owner"
        yield root
    finally:
        pg("pg_ctl", "-D", root / "data", "-w", "stop")


def connect(name):
    os.environ["PGDATABASE"] = name
    return psycopg.connect(autocommit=True)


def fixture_data(db):
    return {
        # log_cnt is an internal WAL preallocation counter, not sequence state.
        table: db.execute(
            "SELECT "
            + ("last_value,is_called" if table.endswith("_seq") else "*")
            + " FROM "
            + table
            + " ORDER BY 1,2"
        ).fetchall()
        for table in (
            "public.settings",
            "public.conversations",
            "unum_hub.environments",
            "unum_vault.secret_uses",
            "unum_vault.secret_uses_id_seq",
            "public.scheduled_runs_sequence_seq",
        )
    }


def seeds(db):
    rows = {}
    for schema, table in db.execute(
        "SELECT schemaname,tablename FROM pg_tables WHERE schemaname IN ('public','unum_hub','unum_vault') AND tablename <> '_sqlx_migrations'"
    ):
        values = db.execute(f"SELECT * FROM {schema}.{table}").fetchall()
        if values:
            rows[table] = values
    require(len(rows["conversations"]) == 1, "main conversation count")
    rows["conversations"] = db.execute(
        "SELECT to_jsonb(c)-ARRAY['id','created_at','updated_at'] FROM public.conversations c"
    ).fetchall()
    return rows


BROWSER_CHECK = """ALTER TABLE public.capsule_projects
    ADD CONSTRAINT capsule_projects_browser_check CHECK (browser IN (0, 1))"""


def extensions(db):
    return [
        list(row)
        for row in db.execute(
            "SELECT extname,extversion,nspname FROM pg_extension "
            "JOIN pg_namespace ON extnamespace=pg_namespace.oid ORDER BY extname"
        )
    ]


# A prior schema rename retained exactly these two PostgreSQL comments.
# Derive both fingerprints in a synthetic DB, never from an operator's dump.
RENAMED_COMMENTS = "COMMENT ON SCHEMA public IS ''; COMMENT ON SCHEMA unum_hub IS 'standard public schema'"


def original_contract():
    with connect("original") as db:
        install(db, {s: plan(s, fresh=False, portable=False) for s in CRATES})
        branch = {
            "source": history(db),
            "schema": sha(schema_dump().encode()),
            "extensions": extensions(db),
        }
        require(
            [len(branch["source"][s]) for s in CRATES] == [67, 3, 8],
            "incomplete original",
        )
        # Derive the postcondition from a separate committed copy. pg_dump cannot
        # see ALTER TABLE in our own uncommitted transaction.
        backup = dump("-Fc")
    with connect("repaired") as db:
        pg("pg_restore", "-w", "--single-transaction", "-d", "repaired", data=backup)
        db.execute(BROWSER_CHECK)
        branch["repaired_schema"] = sha(schema_dump().encode())
        db.execute(RENAMED_COMMENTS)
        branch["renamed_repaired_schema"] = sha(schema_dump().encode())
        db.execute(
            "ALTER TABLE public.capsule_projects DROP CONSTRAINT capsule_projects_browser_check"
        )
        branch["renamed_schema"] = sha(schema_dump().encode())
    return branch


def rehearse(write, original_only=False):
    with sandbox() as root:
        from test_original import exercise_original

        branch = original_contract()
        if original_only:
            contract = load_contract()
            require(contract["original"] == branch, "original contract mismatch")
            exercise_original(contract, root)
            return
        with connect("legacy") as db:
            install(db, {s: plan(s) for s in CRATES})
            expected = schema_dump()
            (root / "old.sql").write_text(expected)
            contract = {
                "revision": REV,
                "schema": sha(expected.encode()),
                "source": history(db),
                "tables": [
                    r[0]
                    for r in db.execute(
                        "SELECT schemaname||'.'||tablename FROM pg_tables WHERE schemaname IN ('public','unum_hub','unum_vault') ORDER BY 1"
                    )
                ],
            }
            original = seeds(db)
            generated = {s: generate(s) for s in CRATES}
        with connect("baseline") as db:
            install(
                db,
                {
                    s: [((1, "baseline", sha(b)), b.decode())]
                    for s, b in generated.items()
                },
            )
            contract["target"] = history(db)
            current = schema_dump()
            (root / "new.sql").write_text(current)
            require(current == expected, "schema differs")
            require(seeds(db) == original, "initial rows differ")
        print("Schema and bootstrap rows match:", list(original))
        for s, b in generated.items():
            if write:
                path(s).write_bytes(b)
            require(path(s).read_bytes() == b, "stale " + s)

        contract["original"] = branch
        if write:
            MANIFEST.write_bytes((json.dumps(contract, indent=2) + "\n").encode())
        require(contract == load_contract(), "contract mismatch")
        exercise(contract, root)
        exercise_original(contract, root)


MANIFEST = HERE / "contract.json"
BLOCK = {
    "non-manifest automation": """SELECT FROM (
        SELECT files FROM public.capsule_projects WHERE has_view=0
        UNION ALL SELECT files FROM public.capsule_history WHERE has_view=0
    ) sources WHERE NOT (files::jsonb ? 'capsule.json')""",
    "legacy attachment object path": "SELECT FROM public.attachments WHERE legacy_object <> 0",
    "legacy settings": """SELECT FROM public.settings WHERE key IN ('agents','instructions','admin_password_hash')
                          OR key LIKE 'capsule-data:%' OR key LIKE 'capsule-account:%'""",
    # Increment 1, no cycle, cache 1: fixed by the schema fingerprint. Do not
    # call nextval/setval: sequence effects would survive transaction rollback.
    "unsafe scheduled_runs sequence": """SELECT FROM public.scheduled_runs_sequence_seq
        WHERE last_value::numeric + is_called::int <= (SELECT max(sequence) FROM public.scheduled_runs)
           OR (is_called AND last_value=9223372036854775807)""",
    "unsafe secret_uses sequence": """SELECT FROM unum_vault.secret_uses_id_seq
        WHERE last_value::numeric + is_called::int <= (SELECT max(id) FROM unum_vault.secret_uses)
           OR (is_called AND last_value=9223372036854775807)""",
    "unknown environment owner": """SELECT FROM unum_hub.environments e WHERE NOT EXISTS
        (SELECT FROM public.accounts a WHERE a.id=e.owner)""",
    "legacy delegation": "SELECT FROM public.settings WHERE key='features' AND value::jsonb ? 'subagents'",
    "missing primary": f"SELECT WHERE NOT EXISTS (SELECT FROM public.accounts WHERE is_primary=1 AND id='{PRIMARY}')",
    "invalid setup flag": """SELECT FROM public.settings WHERE key='setup_completed'
        AND value::jsonb IS DISTINCT FROM 'true'::jsonb""",
    "unbound administrator": """SELECT FROM public.accounts a JOIN public.settings s ON s.owner_id=a.id
        WHERE a.is_primary=1 AND s.key='setup_completed' AND s.value::jsonb IS DISTINCT FROM 'false'::jsonb
          AND NULLIF(a.password_hash,'') IS NULL AND NOT EXISTS
          (SELECT FROM public.oidc_identities i WHERE i.owner_id=a.id AND i.issuer<>'' AND i.identity_hash<>'')""",
    "unbound OIDC session": """SELECT FROM public.sessions s WHERE s.identity_hash IS NOT NULL AND NOT EXISTS
        (SELECT FROM public.oidc_identities i WHERE i.owner_id=s.owner_id AND i.identity_hash=s.identity_hash AND i.issuer<>'')""",
    "missing Connect singleton": """SELECT WHERE NOT EXISTS (SELECT FROM public.connect_identity)
        OR NOT EXISTS (SELECT FROM public.connect_registration) OR NOT EXISTS (SELECT FROM public.connect_settings)""",
    "legacy Connect identity": "SELECT FROM public.connect_identity WHERE state='legacy'",
    "legacy environment": "SELECT FROM unum_hub.environments WHERE record::jsonb ? 'provider'",
    "unbound Vault": """SELECT WHERE NOT EXISTS (SELECT FROM unum_vault.vault_master_key_check)
        AND (EXISTS (SELECT FROM unum_vault.secrets) OR EXISTS (SELECT FROM unum_vault.vault_connect_keys))""",
}


def fields(value, required, optional=""):
    keys = set(required.split())
    if not isinstance(value, dict) or not keys <= value.keys() <= keys.union(
        optional.split()
    ):
        raise ValueError


def strings(items):
    return isinstance(items, list) and all(isinstance(x, str) for x in items)


def unsigned(n):
    return type(n) is int and 0 <= n < 2**64


def identifier(value):
    if not isinstance(value, str) or str(UUID(value)) != value:
        raise ValueError
    return value


def text(value, limit):
    return (
        isinstance(value, str)
        and 0 < len(value.encode()) <= limit
        and not re.search(r"[\x00-\x1f\x7f-\x9f]", value)
    )


# Match EnvRecord, registry::validate_name, and the nested hub/envd wire types.
def validate_record(record, owner, name, token):
    identifier(owner)
    fields(record, "enabled name token", "wsl details mcp_servers")
    if (
        type(record["enabled"]) is not bool
        or record["name"] != name
        or not re.fullmatch("[a-z0-9][a-z0-9-]{0,39}", name)
        or record["token"] != token
        or not re.fullmatch("[0-9a-f]{64}", token)
    ):
        raise ValueError
    if (wsl := record.get("wsl")) is not None:
        fields(wsl, "parent_env distribution version")
        if (
            not re.fullmatch("[a-z0-9][a-z0-9-]{0,39}", wsl["parent_env"])
            or not text(wsl["distribution"], 256)
            or type(wsl["version"]) is not int
            or wsl["version"] not in (1, 2)
        ):
            raise ValueError
    if (details := record.get("details")) is not None:
        fields(details, "display_name description")
        if not all(isinstance(x, str) for x in details.values()):
            raise ValueError
    servers = record.get("mcp_servers", [])
    if not isinstance(servers, list):
        raise TypeError
    for server in servers:
        fields(server, "name transport state", "tools error tool_names")
        if (
            not isinstance(server["name"], str)
            or server["transport"] not in ("stdio", "http")
            or server["state"] not in ("ready", "off", "error", "unchecked")
            or not unsigned(server.get("tools", 0))
            or server.get("error") is not None
            and not isinstance(server["error"], str)
            or server.get("tool_names") is not None
            and not strings(server["tool_names"])
        ):
            raise ValueError


# Offline subset of store/providers.rs. No calls to endpoints or Vault.
def validate_config(config, credential):
    kind = config["kind"]
    if kind == "account":
        fields(config, "kind vendor")
        if config["vendor"] not in ("claude", "codex") or credential is None:
            raise ValueError
    elif kind == "preset":
        fields(config, "kind preset", "base_url")
        url = config.get("base_url")
        if config["preset"] in ("ollama", "lmstudio", "bifrost"):
            if not isinstance(url, str) or not url:
                raise ValueError
        elif url is not None or config["preset"] not in (
            "openai",
            "anthropic",
            "gemini",
            "opencode-go",
            "openrouter",
            "deepseek",
            "groq",
            "mistral",
            "xai",
        ):
            raise ValueError
    elif kind == "custom":
        fields(
            config,
            "kind base_url protocol auth auth_header header_templates extra_body",
            "bifrost",
        )
        if (
            not isinstance(config["base_url"], str)
            or not config["base_url"]
            or config["protocol"] not in ("chat", "responses", "messages", "gemini")
            or not isinstance(config["auth_header"], str)
            or (config["auth"], bool(config["auth_header"]))
            not in [("header", True), ("bearer", False), ("none", False)]
            or not isinstance(config["extra_body"], dict)
            or not all(isinstance(v, str) for v in config["header_templates"].values())
            or type(config.get("bifrost", False)) is not bool
        ):
            raise ValueError
    else:
        raise ValueError


def validate_llm(settings):
    fields(settings, "version providers", "default_model")
    if (
        type(settings["version"]) is not int
        or settings["version"] != 2
        or not isinstance(settings["providers"], list)
    ):
        raise ValueError
    ids = set()
    for provider in settings["providers"]:
        fields(
            provider,
            "id name config bearer header_names model_overrides model_efforts",
            "credential model_input_overrides model_output_overrides codex_version binding_key",
        )
        key = identifier(provider["id"])
        if (
            key in ids
            or not isinstance(provider["name"], str)
            or type(provider["bearer"]) is not bool
        ):
            raise ValueError
        ids.add(key)
        credential = provider.get("credential")
        if credential is not None:
            identifier(credential)
        config = provider["config"]
        validate_config(config, credential)
        if (
            not strings(provider["header_names"])
            or not all(isinstance(v, str) for v in provider["model_efforts"].values())
            or provider.get("binding_key") is not None
            and not isinstance(provider["binding_key"], str)
        ):
            raise ValueError
        for override in provider["model_overrides"].values():
            fields(override, "context_window")
            if not unsigned(override["context_window"]):
                raise ValueError
        for attr in ("model_input_overrides", "model_output_overrides"):
            if not all(unsigned(v) for v in provider.get(attr, {}).values()):
                raise ValueError
        if (version := provider.get("codex_version")) is not None:
            part = r"(?:0|[1-9][0-9]{0,4})"
            if config.get("vendor") != "codex" or not re.fullmatch(
                r"\.".join([part] * 3), version
            ):
                raise ValueError
    if (default := settings.get("default_model")) is not None:
        fields(default, "provider model")
        model = default["model"]
        if (
            default["provider"] not in ids
            or not text(model, 512)
            or model != model.strip()
        ):
            raise ValueError


def unique_object(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError
    return obj


def finite(value):
    number = float(value)
    if not math.isfinite(number):
        raise ValueError
    return number


def invalid_rows(db, query, validator):
    # Do not expose tokens, settings or parser exceptions in diagnostics.
    with db.cursor(name="preflight") as cursor:
        cursor.execute(query)
        for raw, *columns in cursor:
            try:
                obj = json.loads(
                    raw,
                    object_pairs_hook=unique_object,
                    parse_constant=finite,
                    parse_float=finite,
                )
                json.dumps(obj, ensure_ascii=False).encode()
                validator(obj, *columns)
            except (
                ValueError,
                KeyError,
                TypeError,
                AttributeError,
                RecursionError,
                OverflowError,
            ):
                return True
    return False


def history(db):
    return {
        s: db.execute(
            f"SELECT version,description,encode(checksum,'hex'),success FROM {s}._sqlx_migrations ORDER BY version"
        ).fetchall()
        for s in CRATES
    }


def transition(db, contract, apply):
    with db.transaction():
        locked_transition(db, contract, apply)


def locked_transition(db, contract, apply, *, before_objects=False):
    require(not (apply and before_objects), "object preflight is read-only")
    target = {s: [(1, "baseline", sha(path(s).read_bytes()), True)] for s in CRATES}
    require(target == contract["target"], "baseline bytes differ from contract")
    db.execute("SET LOCAL search_path = pg_catalog")
    require(
        db.execute("SHOW session_replication_role").fetchone() == ("origin",),
        "unsafe session",
    )
    db.execute("SET LOCAL lock_timeout='5s'")
    db.execute("SET LOCAL row_security=off")
    db.execute("SELECT pg_advisory_xact_lock(731224041)")
    db.execute(
        "LOCK TABLE " + ",".join(contract["tables"]) + " IN SHARE ROW EXCLUSIVE MODE"
    )
    require(db.info.server_version // 10000 == 18, "requires PostgreSQL 18")
    old = history(db)
    original = old == contract["original"]["source"]
    branch = contract["original"] if original else contract
    require(old == branch["source"], "unsupported SQLx history")
    expected_extensions = branch.get("extensions", [["plpgsql", "1.0", "pg_catalog"]])
    require(extensions(db) == expected_extensions, "unexpected extension")
    require(
        not db.execute(
            "SELECT 1 FROM pg_index WHERE NOT indisvalid OR NOT indisready OR NOT indislive"
        ).fetchone(),
        "invalid index",
    )
    require(
        db.info.host == "127.0.0.1" and db.info.hostaddr == "127.0.0.1", "loopback only"
    )
    target_db = psycopg.conninfo.make_conninfo(
        host="127.0.0.1",
        hostaddr="127.0.0.1",
        port=db.info.port,
        dbname=db.info.dbname,
        user=db.info.user,
    )
    snapshot = db.execute("SELECT pg_export_snapshot()").fetchone()[0]
    fingerprint = sha(schema_dump("-d", target_db, "--snapshot=" + snapshot).encode())
    accepted = [branch["schema"]]
    if original:
        accepted.append(branch["renamed_schema"])
    require(fingerprint in accepted, "schema drift")
    if original:
        require(
            not db.execute(
                "SELECT 1 FROM public.capsule_projects WHERE browser NOT IN (0,1) OR browser IS NULL"
            ).fetchone(),
            "invalid capsule browser",
        )
    from preflight import validate_accounts

    validate_accounts(db)
    blocked = [
        label
        for label, query in BLOCK.items()
        if not (before_objects and label == "legacy attachment object path")
        and db.execute("SELECT EXISTS (" + query + ")").fetchone()[0]
    ]
    if invalid_rows(
        db, "SELECT record,owner,name,token FROM unum_hub.environments", validate_record
    ):
        blocked.append("invalid Hub record")
    if invalid_rows(
        db, "SELECT value FROM public.settings WHERE key='llm'", validate_llm
    ):
        blocked.append("invalid LLM settings")
    require(not blocked, "offline conversion required: " + ", ".join(blocked))
    if apply:
        if original:
            db.execute(BROWSER_CHECK)
        for s in CRATES:
            ledger = s + "._sqlx_migrations"
            db.execute("DELETE FROM " + ledger)
            db.execute(
                f"INSERT INTO {ledger} VALUES (1,'baseline',DEFAULT,true,%s,0)",
                (bytes.fromhex(target[s][0][2]),),
            )
        require(history(db) == target, "ledger write failed")


def populate(db):
    db.execute(
        "INSERT INTO public.account_audit VALUES ('seed',0,%s,%s,'bootstrap')",
        (PRIMARY, PRIMARY),
    )
    db.execute(
        "UPDATE public.accounts SET password_hash='synthetic' WHERE is_primary=1"
    )
    db.execute(
        "INSERT INTO public.settings VALUES (%s,'setup_completed','true')", (PRIMARY,)
    )
    token = uuid4().hex + uuid4().hex
    record = {
        "enabled": True,
        "name": "synthetic",
        "token": token,
        "details": {"display_name": "Fixture", "description": "Synthetic"},
        "mcp_servers": [
            {"name": "fixture", "transport": "stdio", "state": "off", "tools": 0}
        ],
    }
    db.execute(
        "INSERT INTO unum_hub.environments VALUES (%s,%s,%s,%s)",
        (PRIMARY, record["name"], token, json.dumps(record)),
    )
    provider = {
        "id": str(uuid4()),
        "name": "Synthetic",
        "config": {
            "kind": "preset",
            "preset": "ollama",
            "base_url": "http://localhost:11434/v1",
        },
        "bearer": False,
        "header_names": [],
        "model_overrides": {},
        "model_efforts": {},
    }
    settings = {
        "version": 2,
        "providers": [provider],
        "default_model": {"provider": provider["id"], "model": "fixture"},
    }
    db.execute(
        "INSERT INTO public.settings VALUES (%s,'llm',%s)",
        (PRIMARY, json.dumps(settings)),
    )
    db.execute(
        "INSERT INTO unum_vault.secret_uses(secret_id,purpose,target,at) VALUES ('example','fixture','test',1)"
    )


def exercise(contract, root):
    with connect("legacy") as db:
        populate(db)
        backup = dump("-Fc")
        (root / "before.dump").write_bytes(backup)
        full = fixture_data(db)
        before = history(db)
        transition(db, contract, False)
        require(history(db) == before, "dry run changed history")
        failures = [
            f"INSERT INTO public.capsule_projects(id,title,code,owner_id,has_view) VALUES ('old','Old','','{PRIMARY}',0)",
            "UPDATE unum_hub._sqlx_migrations SET success=false WHERE version=1",
            "UPDATE unum_vault._sqlx_migrations SET checksum='' WHERE version=8",
            "UPDATE public._sqlx_migrations SET version=68 WHERE version=67",
            "UPDATE public._sqlx_migrations SET description='different' WHERE version=1",
            "DELETE FROM unum_vault._sqlx_migrations WHERE version=1",
            f"INSERT INTO public.settings VALUES ('{PRIMARY}','agents','{{}}')",
            f"INSERT INTO public.settings VALUES ('{PRIMARY}','features','{{\"subagents\":false}}')",
            "UPDATE public.settings SET value='false' WHERE key='setup_completed'",
            """UPDATE public.settings SET value='{}' WHERE key='llm'""",
            """UPDATE public.settings SET value='{"version":2}' WHERE key='llm'""",
            """UPDATE public.settings SET value='{"version":2.0,"providers":[]}' WHERE key='llm'""",
            """UPDATE public.settings SET value='{"version":2,"providers":[],"providers":[]}' WHERE key='llm'""",
            """UPDATE public.settings SET value='{"version":2,"providers":[{}]}' WHERE key='llm'""",
            """UPDATE public.settings SET value=jsonb_set(value::jsonb,'{providers,0,bearer}','1')::text WHERE key='llm'""",
            """UPDATE public.settings SET value=jsonb_set(value::jsonb,'{providers,0,config}','{"kind":"account","vendor":"codex"}')::text WHERE key='llm'""",
            """UPDATE public.settings SET value=jsonb_set(value::jsonb,'{default_model,model}','" "')::text WHERE key='llm'""",
            "UPDATE unum_hub.environments SET record='{}'",
            "UPDATE unum_hub.environments SET token=repeat('0',64)",
            "UPDATE unum_hub.environments SET name='different'",
            "UPDATE unum_hub.environments SET record=(record::jsonb - 'enabled')::text",
            "UPDATE unum_hub.environments SET record=jsonb_set(record::jsonb,'{enabled}','1')::text",
            "UPDATE unum_hub.environments SET record=jsonb_set(record::jsonb,'{mcp_servers}','[{}]')::text",
            "UPDATE unum_vault.secret_uses SET id=2",
            "UPDATE unum_vault.secret_uses SET id=3",
            f"""INSERT INTO public.scheduled_tasks(id,definition,state,revision,next_at,created_at,updated_at,owner_id)
                VALUES ('task','{{}}','off',1,1,1,1,'{PRIMARY}');
                INSERT INTO public.scheduled_runs(sequence,id,task_id,revision,definition,scheduled_at,state,owner_id)
                VALUES (1,'run','task',1,'{{}}',1,'done','{PRIMARY}')""",
            f"INSERT INTO public.sessions VALUES ('a','{PRIMARY}','fixture','fixture',0,0,'unbound')",
            "UPDATE public.connect_identity SET state='legacy'",
            "UPDATE unum_hub.environments SET record='{\"provider\":true}'",
            "INSERT INTO unum_vault.vault_connect_keys VALUES (1,decode(repeat('00',93),'hex'))",
            "DELETE FROM public.settings WHERE key='setup_completed'",
            "DELETE FROM public.account_audit WHERE action='bootstrap'",
            "UPDATE public.accounts SET password_hash=NULL WHERE is_primary=1",
            f"INSERT INTO public.attachments(id,name,mime,size,created_at,owner_id,legacy_object) VALUES ('a','a','a',0,0,'{PRIMARY}',1)",
        ]
        for stmt in failures:
            with db.transaction(force_rollback=True):
                db.execute(stmt)
                try:
                    locked_transition(db, contract, True)
                except ValueError as e:
                    require(
                        history(db) == before or "_sqlx_migrations" in stmt,
                        "rejection changed ledger",
                    )
                    print("Rejected:", e)
                else:
                    raise ValueError("negative fixture accepted")
        with db.transaction(force_rollback=True):
            locked_transition(db, contract, True)
        require(history(db) == before, "ledger rollback failed")
        transition(db, contract, True)
        require(history(db) == contract["target"], "ledger transition failed")
        require(full == fixture_data(db), "fixture data changed")
        after = seeds(db)
        try:
            transition(db, contract, True)
        except ValueError:
            pass
        else:
            raise ValueError("second application accepted")
    with connect("restored") as db:
        pg("pg_restore", "-w", "--single-transaction", "-d", "restored", data=backup)
        require(
            history(db) == before and seeds(db) == after and fixture_data(db) == full,
            "restore differs",
        )
        transition(db, contract, False)
        db.execute("ALTER TABLE public.settings ADD COLUMN drift text")
        try:
            transition(db, contract, True)
        except ValueError as e:
            require(str(e) == "schema drift", "unexpected rejection")
        else:
            raise ValueError("drift accepted")
        require(history(db) == before, "drift check changed history")
    print(
        "PASS: check, rejection, rollback, transition, replay rejection, backup restore, drift"
    )


def load_contract():
    contract = json.loads(MANIFEST.read_bytes())
    require(contract["revision"] == REV, "wrong contract revision")
    for branch, key in (
        (contract, "source"),
        (contract, "target"),
        (contract["original"], "source"),
    ):
        branch[key] = {
            schema: list(map(tuple, rows)) for schema, rows in branch[key].items()
        }
    return contract


@contextmanager
def offline_restore(service):
    require(service and re.fullmatch("[a-zA-Z0-9_-]+", service), "specify --service")
    for key in list(os.environ):
        if key.startswith("PG") and key not in ("PGSERVICEFILE", "PGPASSFILE"):
            del os.environ[key]
    services = configparser.ConfigParser(interpolation=None)
    require(os.environ.get("PGSERVICEFILE"), "specify PGSERVICEFILE")
    try:
        services.read(os.environ["PGSERVICEFILE"], encoding="utf8")
        params = services[service]
        require(
            params["host"] == params.get("hostaddr", "127.0.0.1") == "127.0.0.1"
            and params["port"].isdigit()
            and 0 < int(params["port"]) <= 65535
            and params["dbname"]
            and params["user"],
            "explicit loopback service required",
        )
    except (configparser.Error, KeyError, UnicodeError):
        raise ValueError("invalid service configuration") from None
    os.environ["PGSERVICE"] = service
    with psycopg.connect(host="127.0.0.1", hostaddr="127.0.0.1", autocommit=True) as db:
        require(
            (db.info.port, db.info.dbname, db.info.user)
            == (int(params["port"]), params["dbname"], params["user"]),
            "service mismatch",
        )
        yield db


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--isolated-restore", action="store_true")
    parser.add_argument(
        "mode", choices=["generate", "test", "test-original", "check", "apply"]
    )
    parser.add_argument("--service", help="explicit libpq service (offline copy only)")
    args = parser.parse_args()
    require_pg_dump()
    if args.mode in ("test", "generate", "test-original"):
        require(not args.service, "synthetic only")
        rehearse(args.mode == "generate", args.mode == "test-original")
    else:
        require(args.isolated_restore, "specify --isolated-restore")
        with offline_restore(args.service) as db:
            transition(db, load_contract(), args.mode == "apply")
        print("PASS:", args.mode)


if __name__ == "__main__":
    try:
        main()
    except (psycopg.Error, subprocess.CalledProcessError) as error:
        raise SystemExit(
            "Database or tool error: "
            + (getattr(error, "sqlstate", None) or type(error).__name__)
        ) from None
