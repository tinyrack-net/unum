# /// script
# requires-python = ">=3.11"
# dependencies = ["psycopg[binary]==3.3.11", "boto3==1.45.11", "moto[s3]==5.2.7"]
# ///
"""uv run tools/rebaseline/test_objects.py (PG18 binaries on PATH)."""

import io
import os
import secrets
import unittest
from contextlib import closing, redirect_stdout
from unittest.mock import Mock, patch
from uuid import UUID

import objects
import run

ENDPOINT = "http://127.0.0.1:59999"
COUNT = 4144
INSERT = """INSERT INTO public.attachments(id,name,mime,size,created_at,owner_id,legacy_object)
            VALUES (%s,'synthetic','application/octet-stream',%s,0,%s,1)"""


def file(index):
    return str(UUID(int=index)), index.to_bytes(4, "big")


def install(db):
    run.install(db, {s: run.plan(s, fresh=False, portable=False) for s in run.CRATES})
    run.populate(db)


class Objects(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        safe = {
            k: v for k, v in os.environ.items() if not k.startswith(("AWS_", "MOTO_"))
        }
        safe.update(
            MOTO_S3_CUSTOM_ENDPOINTS=ENDPOINT,
            AWS_CONFIG_FILE=os.devnull,
            AWS_SHARED_CREDENTIALS_FILE=os.devnull,
            REBASELINE_ACCESS_KEY_ID=secrets.token_hex(),
            REBASELINE_SECRET_ACCESS_KEY=secrets.token_hex(),
        )
        cls.enterClassContext(patch.dict(os.environ, safe, clear=True))
        from moto import mock_aws

        cls.enterClassContext(mock_aws())
        with redirect_stdout(io.StringIO()):
            cls.enterClassContext(run.sandbox())
        cls.s3 = cls.enterClassContext(closing(objects.client(ENDPOINT)))
        # Never fall through to a network endpoint even if Moto fails to intercept.
        cls.enterClassContext(
            patch.object(
                cls.s3._endpoint.http_session,
                "send",
                side_effect=AssertionError("network disabled"),
            )
        )

    def put(self, key, data):
        self.s3.put_object(Bucket=self.bucket, Key=key, Body=data, IfNoneMatch="*")

    def get(self, key):
        return self.s3.get_object(Bucket=self.bucket, Key=key)["Body"].read()

    def setUp(self):
        self.new_bucket()

    def new_bucket(self):
        self.bucket = "offline-" + secrets.token_hex(8)
        self.s3.create_bucket(Bucket=self.bucket)
        self.prefix = f"users/{objects.PRIMARY}/"

    def test_reject_foreign_legacy(self):
        db = Mock()
        db.execute.return_value.fetchall.side_effect = [
            [(objects.PRIMARY,)],
            [(file(1)[0], file(2)[0], 4, 1, "", 0)],
        ]
        with self.assertRaisesRegex(ValueError, "ownership"):
            objects.inspect_rows(db)

    def test_tombstone_and_missing_thumbnail(self):
        with run.connect("baseline") as db:
            install(db)
            name, data = file(1)
            source = "unum/attachments/" + name
            db.execute(INSERT, (name, 4, objects.PRIMARY))
            db.execute(INSERT, (file(2)[0], 4, objects.PRIMARY))
            db.execute(
                "UPDATE attachments SET removal='expired',purged=1 WHERE id=%s",
                (file(2)[0],),
            )
            self.put(source, data)
            original_read = objects.read

            def changed(client, bucket, key, output=None):
                result = original_read(client, bucket, key, output)
                if output is not None:
                    return 4, b"changed"
                return result

            with (
                patch.object(objects, "read", side_effect=changed),
                self.assertRaisesRegex(ValueError, "source changed"),
            ):
                objects.migrate(db, self.s3, self.bucket, apply=True)
            self.assertIsNone(objects.read(self.s3, self.bucket, self.prefix + source))
            report = objects.migrate(db, self.s3, self.bucket, apply=True)
            self.assertEqual((report["purged"], report["copies"]), (1, 1))
            self.assertEqual(
                db.execute(
                    "SELECT sum(legacy_object), sum(purged) FROM attachments"
                ).fetchone(),
                (0, 1),
            )

    def test_bulk(self):
        with run.connect("original") as db:
            install(db)
            contract = run.load_contract()
            with db.cursor() as cursor:
                cursor.executemany(
                    INSERT, [(file(i)[0], 4, objects.PRIMARY) for i in range(COUNT)]
                )
            with self.assertRaisesRegex(ValueError, "legacy attachment"):
                run.transition(db, contract, False)
            for i in range(COUNT):
                name, data = file(i)
                self.put("unum/attachments/" + name, data)
                self.put("unum/thumbnails/" + name, b"thumb" + data)
            result = objects.migrate(db, self.s3, self.bucket, apply=True)
            self.assertEqual(
                result,
                {
                    "rows": COUNT,
                    "apply": True,
                    "objects": COUNT * 2,
                    "copies": COUNT * 2,
                    "purged": 0,
                },
            )
            self.assertEqual(
                db.execute(
                    "SELECT count(*) FROM attachments WHERE legacy_object=0"
                ).fetchone(),
                (COUNT,),
            )
            self.assertEqual(
                objects.migrate(db, self.s3, self.bucket, apply=True)["rows"], 0
            )
            for segment in ("attachments", "thumbnails"):
                for prefix in ("", self.prefix):
                    key = prefix + "unum/" + segment + "/"
                    pages = self.s3.get_paginator("list_objects_v2").paginate(
                        Bucket=self.bucket, Prefix=key
                    )
                    self.assertEqual(sum(page["KeyCount"] for page in pages), COUNT)
            run.transition(db, contract, False)
            run.transition(db, contract, True)
            self.assertEqual(run.history(db), contract["target"])
            print(
                "PG18 original + Moto S3: 4144 originals + 4144 thumbnails; ledger check/apply OK"
            )

    def test_failures(self):
        with run.connect("legacy") as db, run.connect("legacy") as other:
            install(db)
            name, data = file(1)
            source = "unum/attachments/" + name
            thumb = "unum/thumbnails/" + name
            target = self.prefix + source
            db.execute(INSERT, (name, 4, objects.PRIMARY))

            def apply():
                return objects.migrate(db, self.s3, self.bucket, apply=True)

            def unchanged():
                self.assertEqual(
                    db.execute("SELECT legacy_object FROM attachments").fetchall(),
                    [(1,)],
                )

            with self.assertRaisesRegex(ValueError, "missing or wrong size"):
                apply()
            self.put(source, data)
            db.execute("UPDATE attachments SET size=5")
            with self.assertRaisesRegex(ValueError, "missing or wrong size"):
                apply()
            db.execute("UPDATE attachments SET size=4,removal='deleted'")
            with self.assertRaisesRegex(ValueError, "purge"):
                apply()
            db.execute("UPDATE attachments SET removal=''")
            self.put(self.prefix + thumb, b"wrong")
            with self.assertRaisesRegex(ValueError, "conflicting"):
                apply()
            self.put(thumb, b"thumb")
            with self.assertRaisesRegex(ValueError, "conflicting"):
                apply()
            self.assertEqual(self.get(self.prefix + thumb), b"wrong")
            unchanged()

            self.new_bucket()
            self.put(source, data)
            self.put(thumb, b"thumb")
            self.assertEqual(objects.migrate(db, self.s3, self.bucket)["copies"], 2)
            self.assertIsNone(objects.read(self.s3, self.bucket, target))
            unchanged()
            put = self.s3.put_object

            def race(**args):
                put(Bucket=self.bucket, Key=target, Body=b"race", IfNoneMatch="*")
                return put(**args)

            with patch.object(self.s3, "put_object", side_effect=race) as calls:
                with self.assertRaises(objects.ClientError) as error:
                    apply()
                self.assertEqual(
                    error.exception.response["ResponseMetadata"]["HTTPStatusCode"], 412
                )
                self.assertEqual(calls.call_count, 1)
            self.assertEqual(self.get(target), b"race")
            unchanged()

            self.new_bucket()
            self.put(source, data)
            self.put(thumb, b"thumb")
            other.execute("SET lock_timeout='100ms'")

            def lost(**args):
                with self.assertRaises(objects.psycopg.errors.LockNotAvailable):
                    other.execute("UPDATE attachments SET size=6")
                put(**args)
                raise TimeoutError("lost reply")

            with patch.object(self.s3, "put_object", side_effect=lost) as calls:
                with self.assertRaises(TimeoutError):
                    apply()
                self.assertEqual(calls.call_count, 1)
            unchanged()
            self.assertEqual(self.get(target), data)
            self.assertEqual(objects.migrate(db, self.s3, self.bucket)["copies"], 1)

            def corrupt(**args):
                args["Body"] = b"wrong"
                return put(**args)

            with (
                patch.object(self.s3, "put_object", side_effect=corrupt),
                self.assertRaisesRegex(ValueError, "verification"),
            ):
                apply()
            unchanged()
            self.new_bucket()
            self.put(source, data)
            self.put(target, data)
            self.put(thumb, b"thumb")
            with patch.object(self.s3, "put_object", wraps=put) as calls:
                self.assertEqual(apply()["copies"], 1)
                self.assertEqual(calls.call_count, 1)
                self.assertEqual(calls.call_args.kwargs["Key"], self.prefix + thumb)
            self.assertEqual(self.get(source), data)
            self.assertEqual(self.get(thumb), b"thumb")
            self.assertEqual(self.get(self.prefix + thumb), b"thumb")


if __name__ == "__main__":
    unittest.main(verbosity=2)
