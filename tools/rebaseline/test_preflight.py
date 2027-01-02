# /// script
# requires-python = ">=3.11"
# dependencies = ["psycopg[binary]==3.3.11"]
# ///
"""uv run tools/rebaseline/test_preflight.py target/debug/unum-server[.exe]"""

import json
import os
import subprocess
import sys
from pathlib import Path
from unittest.mock import patch
from uuid import uuid4

from preflight import validate_accounts
from run import PRIMARY, connect, path, sandbox


def reject(db, label):
    try:
        validate_accounts(db)
    except ValueError as error:
        assert label in str(error), error
        assert "private-fixture" not in str(error)
    else:
        raise AssertionError(f"expected rejection: {label}")


def setup_cases(db):
    validate_accounts(db)
    for statement in (
        "UPDATE public.accounts SET password_hash='fixture'",
        "UPDATE public.conversations SET item_count=1 WHERE is_main=1",
        f"INSERT INTO public.settings VALUES ('{PRIMARY}','llm','{{}}')",
        f"INSERT INTO public.settings VALUES ('{PRIMARY}','policy','{{}}')",
        f"INSERT INTO public.oidc_identities VALUES ('fixture','issuer','{PRIMARY}')",
        f"INSERT INTO public.sessions VALUES ('expired','{PRIMARY}','test','fixture',0,0,NULL)",
        f"INSERT INTO public.password_reset VALUES ('{PRIMARY}','fixture',0)",
        f"INSERT INTO public.account_audit VALUES ('a',0,'{PRIMARY}','{PRIMARY}','change_password')",
        "INSERT INTO public.accounts VALUES ('other','a@b.invalid',NULL,'A','user','active',0)",
    ):
        with db.transaction(force_rollback=True):
            db.execute(statement)
            reject(db, "missing primary setup_completed")
    with db.transaction(force_rollback=True):
        db.execute(
            "INSERT INTO public.settings VALUES (%s,'setup_completed','false')",
            (PRIMARY,),
        )
        reject(db, "invalid setup flag")
        db.execute("UPDATE public.settings SET value='true'")
        reject(db, "unbound administrator")
        db.execute(
            "INSERT INTO public.oidc_identities VALUES ('fixture','issuer',%s)",
            (PRIMARY,),
        )
        reject(db, "missing account bootstrap audit")
        db.execute(
            f"INSERT INTO public.account_audit VALUES ('a',0,'{PRIMARY}','{PRIMARY}','bootstrap')"
        )
        validate_accounts(db)


def profiles(db):
    # Bootstrap and default profile creation can precede setup.
    db.execute(
        f"INSERT INTO public.account_audit VALUES ('a',0,'{PRIMARY}','{PRIMARY}','bootstrap')"
    )
    agent = {
        "id": str(uuid4()),
        "name": "Example",
        "description": "Test",
        "instructions": "private-fixture",
        "enabled": True,
        "allow_subagent": True,
        "permissions": {},
    }
    value = {"revision": 1, "default_id": agent["id"], "agents": [agent]}
    raw = json.dumps(value)
    db.execute(
        "INSERT INTO public.settings VALUES (%s,'agent_profiles',%s)", (PRIMARY, raw)
    )
    validate_accounts(db)
    with patch.dict(os.environ, UNUM_REBASELINE_SERVER="relative"):
        reject(db, "UNUM_REBASELINE_SERVER")
    db.execute("UPDATE public.accounts SET password_hash='fixture'")
    db.execute(
        "INSERT INTO public.settings VALUES (%s,'setup_completed','true')", (PRIMARY,)
    )
    other = str(uuid4())
    db.execute(
        "INSERT INTO public.accounts VALUES (%s,'a@b.invalid',NULL,'A','user','disabled',0)",
        (other,),
    )
    for bad in (
        raw.replace("{", '{"revision":0,', 1),
        json.dumps(dict(value, default_id=str(uuid4()))),
        json.dumps(
            dict(value, agents=[agent, dict(agent, id=str(uuid4()), name=" EXAMPLE ")])
        ),
        json.dumps(dict(value, agents=[dict(agent, description=" ")])),
        json.dumps(dict(value, agents=[dict(agent, instructions="a" * 16001)])),
        json.dumps(dict(value, agents=[dict(agent, permissions={"bad*name": "ask"})])),
        json.dumps(
            dict(
                value,
                agents=[dict(agent, model={"provider": str(uuid4()), "model": " "})],
            )
        ),
    ):
        with db.transaction(force_rollback=True):
            db.execute(
                "INSERT INTO public.settings VALUES (%s,'agent_profiles',%s)",
                (other, bad),
            )
            reject(db, "agent_profiles")
    db.execute(
        "INSERT INTO public.sessions VALUES ('expired',%s,'test','fixture',0,0,NULL)",
        (PRIMARY,),
    )
    return raw


def readonly(db, raw):
    with db.transaction():
        db.execute("SET TRANSACTION READ ONLY")
        db.execute("SET LOCAL search_path = pg_catalog")
        validate_accounts(db)
        assert db.execute(
            "SELECT value FROM public.settings WHERE key='agent_profiles'"
        ).fetchall() == [(raw,)]
        assert db.execute("SELECT id FROM public.sessions").fetchall() == [("expired",)]


def check_cli(server, root):
    work = root / "empty"
    work.mkdir()
    for payload in (b"private-fixture", b'["{\\"private-fixture\\":0}"]'):
        result = subprocess.run(
            [server, "--check-restored-data"],
            check=False,
            cwd=work,
            input=payload,
            env={"CORE_DATA_DIR": str(work / "data"), "CORE_LISTEN": "invalid"},
            capture_output=True,
            timeout=10,
        )
        assert result.returncode and not result.stdout
        assert b"invalid" in result.stderr and b"private-fixture" not in result.stderr
        assert not list(work.iterdir())


if __name__ == "__main__":
    server = Path(sys.argv[1]).resolve(strict=True)
    os.environ["UNUM_REBASELINE_SERVER"] = str(server)
    with sandbox() as root, connect("baseline") as db:
        assert db.info.server_version // 10000 == 18
        check_cli(server, root)
        db.execute(path("public").read_text(encoding="utf8"))
        with db.transaction():
            setup_cases(db)
            raw = profiles(db)
        readonly(db, raw)
        print("PASS: setup, offline agent_profiles, read-only snapshot, redaction")
