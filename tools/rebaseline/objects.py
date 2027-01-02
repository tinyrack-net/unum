# /// script
# requires-python = ">=3.11"
# dependencies = ["psycopg[binary]==3.3.11", "boto3==1.45.11"]
# ///
"""Before run.py: isolated PG18 restore and private loopback S3 clone ONLY.

Stop all clients and deny other S3 writers throughout (no cross-store atomic
snapshot). Require strong consistency, atomic If-None-Match: *, and scoped
Get/List + destination-only conditional Put, never Delete. Use protected
libpq service/passfile and REBASELINE_ACCESS_KEY_ID / REBASELINE_SECRET_ACCESS_KEY.
No ambient AWS profile. Use a private scratch volume for large objects.
After ANY failure inspect both stores offline before manually running a fresh
check. Identical completed copies can be reused. Never clean up originals.
"""

import argparse
import hashlib
import json
import logging
import os
import re
import tempfile
from contextlib import closing
from uuid import UUID

import boto3
import psycopg
import run
from botocore.config import Config
from botocore.exceptions import ClientError

PRIMARY = "00000000-0000-4000-8000-000000000001"
MAX_PUT = 5 * 1024**3  # no multipart; refuse larger streamed attachments


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def read(s3, bucket, key, output=None):
    try:
        response = s3.get_object(Bucket=bucket, Key=key)
    except ClientError as error:
        info = error.response
        if (
            info["Error"]["Code"] == "NoSuchKey"
            and info["ResponseMetadata"]["HTTPStatusCode"] == 404
        ):
            return None
        raise
    size = 0
    digest = hashlib.sha256()
    with closing(response["Body"]) as body:
        length = response["ContentLength"]
        require(
            response["ResponseMetadata"]["HTTPStatusCode"] == 200
            and 0 <= length <= MAX_PUT,
            "unsupported object",
        )
        while chunk := body.read(1024**2):
            size += len(chunk)
            require(size <= length, "oversized body")
            digest.update(chunk)
            if output is not None:
                output.write(chunk)
    require(size == length, "incomplete body")
    return size, digest.digest()


def inspect_rows(db):
    require(
        db.execute("SELECT id FROM public.accounts WHERE is_primary=1").fetchall()
        == [(PRIMARY,)],
        "invalid primary",
    )
    rows = db.execute("""SELECT id,owner_id,size,legacy_object,removal,purged
                         FROM public.attachments WHERE legacy_object IS DISTINCT FROM 0
                         ORDER BY id""").fetchall()
    for ident, owner, size, legacy, removal, purged in rows:
        require(
            owner == PRIMARY and legacy == 1 and str(UUID(ident)) == ident,
            "invalid ownership or id",
        )
        require(0 <= size <= MAX_PUT, "unsupported size")
        require(
            (removal == "" and purged == 0)
            or (removal in ("deleted", "expired") and purged == 1),
            "incomplete or inconsistent purge",
        )
    return rows


def migrate(db, s3, bucket, *, apply=False):
    """Use an idle autocommit connection and a no-retry S3 client."""
    require(
        db.autocommit
        and db.info.transaction_status == psycopg.pq.TransactionStatus.IDLE
        and db.info.server_version // 10000 == 18,
        "require idle PG18",
    )
    require(s3.meta.config.retries.get("total_max_attempts") == 1, "unsafe retries")
    with db.transaction():
        run.locked_transition(db, run.load_contract(), False, before_objects=True)
        rows = inspect_rows(db)
        plan = []
        for ident, _, size, _, _, purged in rows:
            for kind in ("attachments", "thumbnails"):
                source = f"unum/{kind}/{ident}"
                target = f"users/{PRIMARY}/{source}"
                expected = read(s3, bucket, source)
                existing = read(s3, bucket, target)
                if purged:
                    require(expected is None, "unexpected purged object")
                elif kind == "attachments":
                    require(
                        expected is not None and expected[0] == size,
                        "missing or wrong size",
                    )
                require(
                    existing is None or existing == expected, "conflicting destination"
                )
                plan.append((source, target, expected, existing != expected))

        if apply and rows:
            for source, target, expected, missing in plan:
                if missing:
                    with tempfile.SpooledTemporaryFile(max_size=8 * 1024**2) as data:
                        require(
                            read(s3, bucket, source, data) == expected, "source changed"
                        )
                        data.seek(0)
                        s3.put_object(
                            Bucket=bucket, Key=target, Body=data, IfNoneMatch="*"
                        )
            # Include reused objects and absences. ETags and metadata aren't digests.
            for source, target, expected, _ in plan:
                require(
                    read(s3, bucket, source) == expected
                    and read(s3, bucket, target) == expected,
                    "verification failed",
                )
            require(inspect_rows(db) == rows, "rows changed")
            changed = db.execute(
                """UPDATE public.attachments SET legacy_object=0
                WHERE owner_id=%s AND legacy_object=1 RETURNING id""",
                (PRIMARY,),
            ).fetchall()
            require(
                sorted(i for (i,) in changed) == sorted(row[0] for row in rows)
                and not inspect_rows(db),
                "incomplete update",
            )
    return {
        "apply": apply,
        "rows": len(rows),
        "purged": sum(row[-1] for row in rows),
        "objects": sum(e is not None for _, _, e, _ in plan),
        "copies": sum(m for _, _, _, m in plan),
    }


def client(endpoint):
    require(
        re.fullmatch(r"https?://127\.0\.0\.1:[1-9][0-9]{0,4}", endpoint),
        "loopback only",
    )
    s3 = boto3.session.Session().client(
        "s3",
        endpoint_url=endpoint,
        region_name="us-east-1",
        aws_access_key_id=os.environ["REBASELINE_ACCESS_KEY_ID"],
        aws_secret_access_key=os.environ["REBASELINE_SECRET_ACCESS_KEY"],
        config=Config(
            retries={"total_max_attempts": 1},
            proxies={},
            s3={"addressing_style": "path"},
        ),
    )

    # S3 region redirects can otherwise retry independently of the retry budget.
    def once(request, **kwargs):
        attempt = request.headers.get("amz-sdk-request", b"").split(b";", 1)[0]
        require(
            request.url.startswith(endpoint + "/") and attempt == b"attempt=1",
            "redirect or replay",
        )

    s3.meta.events.register("before-send.s3", once)
    return s3


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, "Invalid arguments; see --help.\n")


def main():
    logging.disable(logging.CRITICAL)
    parser = Parser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--isolated-restore", action="store_true", required=True)
    for name in ("service", "endpoint", "bucket"):
        parser.add_argument("--" + name, required=True)
    parser.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    for key in list(os.environ):
        if key.startswith("AWS_"):
            del os.environ[key]
    os.environ.update(
        AWS_CONFIG_FILE=os.devnull,
        AWS_SHARED_CREDENTIALS_FILE=os.devnull,
        AWS_EC2_METADATA_DISABLED="true",
    )
    require(
        re.fullmatch(r"[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]", args.bucket)
        and ".." not in args.bucket
        and args.service,
        "invalid target",
    )
    run.require_pg_dump()
    with run.offline_restore(args.service) as db, closing(client(args.endpoint)) as s3:
        print(json.dumps(migrate(db, s3, args.bucket, apply=args.apply)))


if __name__ == "__main__":
    try:
        main()
    except (Exception, KeyboardInterrupt):  # noqa: BLE001 - redact SDK and SQL errors
        raise SystemExit(
            "Stopped. Inspect isolated DB and objects; write outcome may be unknown."
        ) from None
