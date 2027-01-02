# /// script
# requires-python = ">=3.11"
# dependencies = ["psycopg[binary]==3.3.11", "websockets>=15"]
# ///
"""uv run --offline tools/rebaseline/binaries.py OLD_EXE NEW_EXE (PG18 on PATH).

Build each with cargo build --locked -p unum-core --bin unum-server, first
from a git archive of run.REV, then the working tree. Preserve distinct copies.
Only accepts binaries, never a database, data directory or server endpoint.
"""

import argparse
import hashlib
import http.client
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import threading
import time
from contextlib import contextmanager
from pathlib import Path

import run
from run import require
from websockets.sync.client import connect

sys.path.insert(0, str(run.ROOT / "scripts"))
from mock_llm import Handler, Server

EMAIL = "rehearsal@example.test"
TEXT = "Synthetic baseline @say preserved"


def api(addr, path, token=None, *, upload=None, **body):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    client = http.client.HTTPConnection(addr, timeout=15)
    try:
        client.request(
            "POST" if body or upload is not None else "GET",
            "/api/" + path,
            json.dumps(body) if body else upload,
            headers,
        )
        response = client.getresponse()
        require(response.status == 200, f"{path}: HTTP {response.status}")
        return (
            response.read() if path.startswith("attachments/") else json.load(response)
        )
    finally:
        client.close()


@contextmanager
def server(exe, root, database, label, code, mock, *, storage=None):
    # Bind port zero in the child. Never probe a guessed address for readiness.
    password, port = os.environ["PGPASSWORD"], os.environ["PGPORT"]
    env = {k: os.environ[k] for k in ("PATH", "SYSTEMROOT") if k in os.environ}
    env.update(
        TEMP=str(root),
        TMP=str(root),
        HOME=str(root),
        USERPROFILE=str(root),
        CORE_LISTEN="127.0.0.1:0",
        CORE_SETUP_CODE=code,
        CORE_CONNECT_ENABLED="false",
        BROWSER_BACKEND="disabled",
        CORE_DATA_DIR=str(root / database),
        VAULT_KEY_FILE=str(root / "fixture.key"),
        LLM_BASE_URL=mock,
        NO_PROXY="*",
        RUST_LOG="unum_server=info",
        DATABASE_URL=f"postgres://owner:{password}@127.0.0.1:{port}/{database}?sslmode=disable",
    )
    if storage:
        endpoint, bucket = storage
        require(re.fullmatch(r"http://127\.0\.0\.1:[0-9]+", endpoint), "fixture only")
        env.update(
            CORE_FILES_S3_BUCKET=bucket,
            AWS_ENDPOINT=endpoint,
            AWS_ALLOW_HTTP="true",
            AWS_REGION="us-east-1",
            AWS_EC2_METADATA_DISABLED="true",
            AWS_ACCESS_KEY_ID=os.environ["REBASELINE_ACCESS_KEY_ID"],
            AWS_SECRET_ACCESS_KEY=os.environ["REBASELINE_SECRET_ACCESS_KEY"],
        )
    log = root / (label + ".log")
    with (
        log.open("xb") as output,
        subprocess.Popen(
            [exe],
            cwd=root,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=output,
            stderr=subprocess.STDOUT,
        ) as child,
    ):
        try:
            for _ in range(600):
                require(child.poll() is None, f"{label} exited; see {log}")
                lines = re.sub(rb"\x1b\[[0-9;]*m", b"", log.read_bytes())
                match = re.search(rb"unum-server listening.*?127\.0\.0\.1:(\d+)", lines)
                if match:
                    yield "127.0.0.1:" + match[1].decode()
                    return
                time.sleep(0.05)
            raise TimeoutError(f"{label} not ready; see {log}")
        finally:
            child.terminate()
            child.wait(15)


def chat(addr, token, cid=None):
    with connect(f"ws://{addr}/ws?token={token}", proxy=None, open_timeout=10) as ws:
        ws.send(json.dumps({"type": "open", "id": cid}))
        opened = json.loads(ws.recv(timeout=10))
        require(opened["type"] == "opened", "open chat")
        if cid:
            return [
                (i["type"], i["text"])
                for i in opened["items"]
                if i["type"] in ("user", "assistant")
            ]
        ws.send(json.dumps({"type": "user_message", "text": TEXT}))
        for _ in range(100):
            event = json.loads(ws.recv(timeout=15))
            if event["type"] == "created":
                cid = event["conversation"]["id"]
            if event["type"] == "turn_done":
                require(cid, "missing chat")
                return cid
        raise TimeoutError("turn not complete")


def verify(addr, token, cid):
    me = api(addr, "me", token)
    require(me["role"] == "admin" and me["email"] == EMAIL, "account changed")
    require(
        [c["id"] for c in api(addr, "conversations", token) if not c["is_main"]]
        == [cid],
        "conversation changed",
    )
    require(
        chat(addr, token, cid) == [("user", TEXT), ("assistant", "preserved")],
        "transcript changed",
    )
    return me["id"], api(addr, "settings/providers", token)["providers"][0]["id"]


def preserved(db):
    # Synthetic rows only. Never print stored ciphertext, credentials or sessions.
    return [
        db.execute(query).fetchall()
        for query in (
            "SELECT owner,name,token,record FROM unum_hub.environments ORDER BY name",
            "SELECT id,sealed FROM unum_vault.secrets ORDER BY id",
            "SELECT owner_id,value FROM public.settings WHERE key='agent_profiles' ORDER BY owner_id",
            "SELECT owner_id,id,size,legacy_object FROM public.attachments ORDER BY id",
        )
    ]


def rehearse(old, new, root, mock, original_plan):
    original = bool(original_plan)
    contract = run.load_contract()
    source = contract["original"]["source"] if original else contract["source"]
    if original:
        # Seed just through the two historical branch points. Let the real old
        # binary perform 35..67 plus Hub and Vault migrations on startup.
        with run.connect("legacy") as db:
            run.install(db, {"public": original_plan})
    payload = secrets.token_bytes(4096)
    code, password = secrets.token_hex(12).upper(), secrets.token_urlsafe()
    (root / "fixture.key").write_bytes(secrets.token_bytes(32))
    credentials = {"email": EMAIL, "password": password, "device_name": "rehearsal"}
    with server(old, root, "legacy", "old", code, mock) as addr:
        token = api(addr, "setup", setup_code=code, **credentials)["token"]
        draft = api(
            addr,
            "llm/connections/check",
            token,
            connection={
                "kind": "custom",
                "base_url": mock,
                "protocol": "chat",
                "auth": "none",
            },
        )
        api(
            addr,
            "settings/providers",
            token,
            draft_id=draft["draft_id"],
            name="mock",
            default_model="mock-model",
        )
        api(addr, "envs", token, name="synthetic")
        secret_id = api(
            addr,
            "vault/secrets",
            token,
            kind="api_token",
            name="synthetic",
            origins=["https://example.test"],
            fields={"token": secrets.token_hex()},
        )["id"]
        attachment = (
            "attachments/"
            + api(addr, "attachments?name=sample.bin", token, upload=payload)["id"]
        )
        require(api(addr, attachment, token) == payload, "original attachment")
        cid = chat(addr, token)
        expected = verify(addr, token, cid)
    shutil.copytree(root / "legacy" / "objects", root / "restored" / "objects")
    with run.connect("legacy") as db:
        require(run.history(db) == source, "old Rust history")
        initial = preserved(db)
        require(all(initial), "missing preservation fixture")
        backup = run.dump("-Fc")
        (root / "legacy.dump").write_bytes(backup)
        print("PASS old Rust migrations, API fixture, backup", len(backup))
    with run.connect("restored") as db:
        run.pg(
            "pg_restore", "-w", "--single-transaction", "-d", "restored", data=backup
        )
        run.transition(db, contract, False)
        require(
            run.history(db) == source and preserved(db) == initial,
            "check changed history or data",
        )
        print("PASS restore + check")
        run.transition(db, contract, True)
        require(run.history(db) == contract["target"], "apply history")
        require(preserved(db) == initial, "application rows changed")
        if original:
            require(
                run.extensions(db) == contract["original"]["extensions"],
                "extension drift",
            )
            require(
                run.sha(run.schema_dump().encode())
                == contract["original"]["repaired_schema"],
                "unexpected repaired schema",
            )
        print("PASS apply")
    for label in ("new", "restart1", "restart2"):
        with server(new, root, "restored", label, code, mock) as addr:
            require(
                api(addr, "me", token)["id"] == expected[0], "original session lost"
            )
            require(
                api(addr, attachment, token) == payload, "restored attachment changed"
            )
            require(
                api(addr, "vault/secrets", token)[0]["id"] == secret_id,
                "vault record changed",
            )
            require(
                api(addr, "envs", token)[0]["name"] == "synthetic", "pairing changed"
            )
            fresh = api(addr, "auth/login", **credentials)["token"]
            require(
                verify(addr, fresh, cid) == expected, "account or provider ID changed"
            )
        with run.connect("restored") as db:
            require(run.history(db) == contract["target"], "startup history")
            require(preserved(db) == initial, "startup rewrote restored data")
        print(
            "PASS",
            label,
            "session, pairing, vault, files, provider, conversation, transcript, history",
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("old", "new"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    old, new = args.old.resolve(strict=True), args.new.resolve(strict=True)
    hashes = []
    for exe in (old, new):
        with exe.open("rb") as f:
            hashes.append(hashlib.file_digest(f, "sha256").hexdigest())
        print(exe.name, hashes[-1])
    require(hashes[0] != hashes[1], "identical binaries")
    # Read the pinned Git objects before stripping all ambient Git configuration.
    original_plan = list(run.plan("public", fresh=False, portable=False))[:34]
    for name in list(os.environ):
        if name.upper() not in (
            "PATH",
            "SYSTEMROOT",
            "TEMP",
            "TMP",
            "TMPDIR",
            "LD_LIBRARY_PATH",
        ):
            del os.environ[name]
    os.environ["UNUM_REBASELINE_SERVER"] = str(new)
    for original in (False, True):
        print(
            "Testing",
            "original + pg_trgm" if original else "fresh + portable",
            flush=True,
        )
        with run.sandbox() as root, Server(("127.0.0.1", 0), Handler) as mock:
            threading.Thread(target=mock.serve_forever, daemon=True).start()
            try:
                rehearse(
                    old,
                    new,
                    root,
                    f"http://127.0.0.1:{mock.server_port}/v1",
                    original_plan if original else None,
                )
            finally:
                mock.shutdown()


if __name__ == "__main__":
    main()
