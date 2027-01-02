"""Original 67/3/8 branch. Run via `uv run tools/rebaseline/run.py test-original`."""

import os

import psycopg
from run import (
    PRIMARY,
    RENAMED_COMMENTS,
    connect,
    dump,
    extensions,
    fixture_data,
    history,
    locked_transition,
    pg,
    populate,
    require,
    schema_dump,
    sha,
    start_fixture,
    transition,
)


def state(db, contract):
    # Include every non-ledger row (including generated IDs and timestamps),
    # and the two sequences without their internal WAL counters.
    rows = {
        table: db.execute(
            f"SELECT row_to_json(t)::text FROM {table} t ORDER BY 1"
        ).fetchall()
        for table in contract["tables"]
        if not table.endswith("._sqlx_migrations")
    }
    return rows, fixture_data(db)


def search_index(db):
    db.execute("SET enable_seqscan=off")
    query = """SELECT search_text FROM public.conversation_entries
               WHERE search_text <> '' AND search_text LIKE '%fixture%'"""
    plan = db.execute("EXPLAIN " + query).fetchall()
    require(
        any("Index Scan on conversation_search " in row[0] for row in plan),
        "GIN not used",
    )
    require(
        db.execute(query).fetchall() == [("original fixture",)], "search result changed"
    )
    db.execute("RESET enable_seqscan")
    return db.execute("""SELECT e.oid, c.oid, c.relfilenode FROM pg_extension e, pg_class c
        WHERE e.extname='pg_trgm' AND c.oid='public.conversation_search'::regclass""").fetchone()


def rejected(db, contract, reason):
    before = history(db)
    for apply in (False, True):
        try:
            if db.info.transaction_status == psycopg.pq.TransactionStatus.INTRANS:
                locked_transition(db, contract, apply)
            else:
                transition(db, contract, apply)
        except ValueError as exc:
            require(reason in str(exc), "unexpected rejection: " + str(exc))
        else:
            raise ValueError("accepted: " + reason)
        require(history(db) == before, "changed rejected ledger")


def exercise_original(contract, root):
    branch = contract["original"]
    with connect("original") as db:
        require(history(db) == branch["source"], "wrong original history")
        populate(db)
        db.execute(
            """INSERT INTO public.capsule_projects(id,title,code,browser,owner_id)
                      VALUES ('fixture','Synthetic','',1,%s)""",
            (PRIMARY,),
        )
        db.execute("""INSERT INTO public.conversation_entries
                      (conversation_id,stream,position,payload,search_text,owner_id)
                      SELECT id,'items',0,'{}','original fixture',owner_id
                      FROM public.conversations WHERE is_main=1""")
        db.execute("UPDATE public.conversations SET item_count=1 WHERE is_main=1")
        identity = search_index(db)
        before = state(db, contract)
        backup = dump("-Fc")
        (root / "original.dump").write_bytes(backup)
        for version in (13, 34):
            with db.transaction(force_rollback=True):
                db.execute(
                    "UPDATE public._sqlx_migrations SET checksum=%s WHERE version=%s",
                    (
                        bytes.fromhex(contract["source"]["public"][version - 1][2]),
                        version,
                    ),
                )
                rejected(db, contract, "unsupported SQLx history")
        with db.transaction(force_rollback=True):
            db.execute("UPDATE public.capsule_projects SET browser=2")
            rejected(db, contract, "invalid capsule browser")
        # pg_dump must follow the connected database, not ambient PGDATABASE.
        os.environ["PGDATABASE"] = "legacy"
        try:
            transition(db, contract, False)
        finally:
            os.environ["PGDATABASE"] = "original"
        require(
            history(db) == branch["source"]
            and state(db, contract) == before
            and sha(schema_dump().encode()) == branch["schema"],
            "dry run changed original",
        )
        with db.transaction(force_rollback=True):
            locked_transition(db, contract, True)
            require(history(db) == contract["target"], "wrong uncommitted history")
        require(
            history(db) == branch["source"]
            and state(db, contract) == before
            and sha(schema_dump().encode()) == branch["schema"],
            "rollback changed original",
        )
        transition(db, contract, True)
        rejected(db, contract, "unsupported SQLx history")
        try:
            with db.transaction(force_rollback=True):
                db.execute("UPDATE public.capsule_projects SET browser=2")
        except psycopg.errors.CheckViolation as exc:
            require(
                exc.diag.constraint_name == "capsule_projects_browser_check",
                "wrong CHECK",
            )
        else:
            raise ValueError("browser constraint missing")

    # Restart only the disposable cluster created by run.sandbox().
    pg("pg_ctl", "-D", root / "data", "-w", "stop")
    start_fixture(root)
    with connect("original") as db:
        require(history(db) == contract["target"], "restart history")
        require(state(db, contract) == before, "original data changed")
        require(
            sha(schema_dump().encode()) == branch["repaired_schema"], "unexpected DDL"
        )
        require(
            extensions(db) == branch["extensions"] and identity == search_index(db),
            "extension or search index replaced",
        )
    with connect("original_restore") as db:
        pg(
            "pg_restore",
            "-w",
            "--single-transaction",
            "-d",
            "original_restore",
            data=backup,
        )
        require(
            history(db) == branch["source"] and state(db, contract) == before,
            "original backup differs",
        )
        search_index(db)
        transition(db, contract, False)
        db.execute("ALTER INDEX public.conversation_search RENAME TO unexpected_index")
        rejected(db, contract, "schema drift")
        db.execute("ALTER INDEX public.unexpected_index RENAME TO conversation_search")
        db.execute("COMMENT ON SCHEMA unum_hub IS 'unexpected'")
        rejected(db, contract, "schema drift")
        db.execute(RENAMED_COMMENTS)
        transition(db, contract, False)
        transition(db, contract, True)
        require(
            sha(schema_dump().encode()) == branch["renamed_repaired_schema"],
            "renamed schema drift",
        )
        require(state(db, contract) == before, "renamed restore data changed")
    print(
        "PASS: original 67/3/8, mixed history rejection, browser CHECK, rollback, "
        "restart, all rows, pg_trgm GIN, restore, index drift"
    )
