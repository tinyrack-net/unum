# /// script
# requires-python = ">=3.11"
# dependencies = ["psycopg[binary]==3.3.11", "websockets>=15", "boto3==1.45.11", "moto[server]==5.2.7"]
# ///
"""End-to-end rehearsal with real loopback S3 requests; no external configuration."""

import hashlib
import json
import logging
import os
import secrets
import subprocess
import sys
import threading
from contextlib import closing
from pathlib import Path
from uuid import uuid4

import binaries
import objects
import run
from run import require


def exercise(root, old, new, port, mock):
    endpoint = f"http://127.0.0.1:{port}"
    bucket = "synthetic-" + uuid4().hex
    os.environ.update(
        REBASELINE_ACCESS_KEY_ID=secrets.token_hex(10),
        REBASELINE_SECRET_ACCESS_KEY=secrets.token_hex(20),
        UNUM_REBASELINE_SERVER=str(new),
    )
    ident = str(uuid4())
    source = f"unum/attachments/{ident}"
    target = f"users/{run.PRIMARY}/{source}"
    # Cross the spooled-file threshold to cover disk-backed uploads too.
    data = secrets.token_bytes(8 * 1024**2 + 317)
    code = secrets.token_hex(12).upper()
    (root / "fixture.key").write_bytes(secrets.token_bytes(32))
    with closing(objects.client(endpoint)) as s3, run.connect("original") as db:
        s3.create_bucket(Bucket=bucket)
        run.install(
            db, {s: run.plan(s, fresh=False, portable=False) for s in run.CRATES}
        )
        with binaries.server(
            old, root, "original", "old", code, mock, storage=(endpoint, bucket)
        ) as addr:
            token = binaries.api(
                addr,
                "setup",
                setup_code=code,
                email=binaries.EMAIL,
                password=secrets.token_urlsafe(),
                device_name="fixture",
            )["token"]
        db.execute(
            """INSERT INTO public.attachments(id,owner_id,conversation_id,name,mime,size,created_at,legacy_object)
            SELECT %s, owner_id, id, 'sample.bin','application/octet-stream',%s, floor(extract(epoch from now())),1
            FROM public.conversations WHERE owner_id=%s AND is_main=1""",
            (ident, len(data), run.PRIMARY),
        )
        s3.put_object(Bucket=bucket, Key=source, Body=data, IfNoneMatch="*")

        def verify(exe, label):
            with binaries.server(
                exe, root, "original", label, code, mock, storage=(endpoint, bucket)
            ) as addr:
                require(
                    binaries.api(addr, "attachments/" + ident, token) == data,
                    "attachment bytes changed",
                )

        verify(old, "read-old")
        service = root / "service.conf"
        service.write_text(
            f"[fixture]\nhost=127.0.0.1\nport={db.info.port}\ndbname=original\nuser=owner\n",
            encoding="ascii",
        )
        password = root / "passfile"
        with password.open("x", encoding="ascii") as out:
            os.chmod(password, 0o600)
            out.write(
                f"127.0.0.1:{db.info.port}:original:owner:{os.environ['PGPASSWORD']}\n"
            )
        env = dict(os.environ, PGSERVICEFILE=str(service), PGPASSFILE=str(password))

        def cli(script, *args):
            cmd = [
                sys.executable,
                "-B",
                str(run.HERE / script),
                *args,
                "--isolated-restore",
                "--service",
                "fixture",
            ]
            result = subprocess.run(
                cmd,
                env=env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                timeout=120,
                check=False,
            )
            require(result.returncode == 0, f"{script} failed; no retries")
            return result.stdout

        args = ["--endpoint", endpoint, "--bucket", bucket]
        check = json.loads(cli("objects.py", *args))
        require(
            check["copies"] == 1
            and not check["apply"]
            and objects.read(s3, bucket, target) is None,
            "unsafe dry run",
        )
        result = json.loads(cli("objects.py", *args, "--apply"))
        require(result["copies"] == 1 and result["apply"], "unexpected copy count")
        cli("run.py", "check")
        cli("run.py", "apply")
        verify(new, "read-new")
        verify(new, "read-restart")
        require(
            objects.read(s3, bucket, source)
            == objects.read(s3, bucket, target)
            == (len(data), hashlib.sha256(data).digest()),
            "source or destination drift",
        )
        print(
            "PASS loopback HTTP S3: old read, dry run, conditional copy, references, ledger, new read, restart, original intact"
        )


def main():
    old, new = (Path(x).resolve(strict=True) for x in sys.argv[1:])
    for key in list(os.environ):
        if key.startswith(("AWS_", "PG", "MOTO_", "REBASELINE_")):
            del os.environ[key]
    os.environ.update(
        S3_IGNORE_SUBDOMAIN_BUCKETNAME="true",
        AWS_EC2_METADATA_DISABLED="true",
        AWS_CONFIG_FILE=os.devnull,
        AWS_SHARED_CREDENTIALS_FILE=os.devnull,
    )
    logging.disable(logging.CRITICAL)
    from moto.server import create_backend_app
    from werkzeug.serving import make_server

    with (
        run.sandbox() as root,
        binaries.Server(("127.0.0.1", 0), binaries.Handler) as mock,
        make_server("127.0.0.1", 0, create_backend_app("s3"), threaded=True) as s3,
    ):
        for server in (s3, mock):
            threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            exercise(
                root,
                old,
                new,
                s3.server_port,
                f"http://127.0.0.1:{mock.server_port}/v1",
            )
        finally:
            s3.shutdown()
            mock.shutdown()


if __name__ == "__main__":
    main()
