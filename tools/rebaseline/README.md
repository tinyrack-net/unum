# One-time PostgreSQL baseline transition

Only for a dedicated offline restore. Do not run a server against a production
copy to validate it: startup enables retention, scheduled work, Connect and
other writers. Loopback is not proof of isolation. Never tunnel to production.
Keep automatic rollout suspended until a separately approved cutover.

## Synthetic regression

Use Python 3.11+, uv, PostgreSQL 18.7+ (18.x) including `pg_trgm` and matching
utilities on PATH. Run as a non-root user with Git object `d5bf381` available.
`OLD` and `NEW` below are separate absolute paths to the reviewed binaries.
These tests use generated data only, not deployment URLs or credentials.

```sh
python scripts/verify.py test rebaseline
uv run tools/rebaseline/test_preflight.py "$NEW"
uv run tools/rebaseline/binaries.py "$OLD" "$NEW"
uv run tools/rebaseline/test_s3_http.py "$OLD" "$NEW"
```

The two source histories are **not interchangeable**. `contract.json` pins
SQLx descriptions and checksums, schema fingerprints and expected extensions:

- Portable: the stateless fresh-install branch without optional extensions.
- Original: the original 67/3/8 SQL history, `pg_trgm` 1.6 and its GIN index.
  The transition adds the missing browser constraint after checking all rows.
  The extension, index and physical column order are preserved. The only
  alternate fingerprint is derived from the two schema comments left by the
  earlier schema rename. Other comment and DDL changes are rejected.

Only the three checked-in version-1 baselines are recorded. Mixed histories,
unexpected schema or extension drift, invalid indexes, unbound identities,
missing setup evidence, obsolete data and unsafe sequences stop the operation.
`generate` rewrites the contract and SQL; never use it to accept an unknown DB.

## Offline procedure (separate approval)

1. Require a consistent DB backup, independent object-store copy and matching
   original Vault key under separate custody. Verify the restore independently.
   Remove external routes, credentials and service integrations. Block egress,
   other clients, scheduled work, cleanup jobs, DDL and object mutations. Never
   share the live bucket with the rehearsal. Confirm target ownership, ACLs,
   backup integrity and recovery points separately; schema hashes omit ACLs.
2. Use an explicit protected libpq service file (`PGSERVICEFILE`, service
   `offline_copy`, host `127.0.0.1`, explicit port, database and owner) and
   protected passfile. Point `UNUM_REBASELINE_SERVER` at the reviewed new binary
   by absolute path. For existing agent profiles the tool pipes the original
   strings as a JSON array to `--check-restored-data`. This mode performs only
   local decoding and validation, with no DB connection or background work.
3. If legacy objects exist, provide a dedicated loopback S3 clone. Require
   strong consistency, atomic conditional writes, read/list and destination-only
   create permissions; no delete permission. Use the isolated credentials
   described by `objects.py --help`, never command-line secrets. Reserve space
   for the copies and a private scratch file up to the largest object (5 GiB
   maximum). The bucket must remain frozen except for this process.

```sh
uv run tools/rebaseline/objects.py --isolated-restore --service offline_copy --endpoint "$ENDPOINT" --bucket "$BUCKET"
```

Review the dry-run counts before separately authorizing `--apply`. Both modes
check the source schema and every blocker except legacy path flags. Copy only
missing keys, verify length and SHA-256 over actual bytes (including thumbnails
when present), then switch references in one DB transaction. Originals remain.
Conflicts, incomplete purges and verification failures stop the transaction.
S3 and PostgreSQL cannot commit atomically. After an uncertain write, inspect
both stores before any manual resumption; never retry blindly. A new dry run can
recognize verified copies. Do not manually clear flags or delete originals.

4. Check the isolated DB again. The check takes locks but changes no rows.

```sh
uv run tools/rebaseline/run.py check --isolated-restore --service offline_copy
```

5. Only on approval, replace `check` with `apply`. The same checks run under
   locks before updating all three ledgers and any required CHECK constraint
   in one transaction. Replay is refused. Verify the three histories, data,
   object reads, owner isolation, key and account access before accepting a
   restore. Normal server smoke tests are for disposable synthetic data only.
   Rollback uses the intact pre-transition DB, objects, key and old binary as
   a unit. Never start the old binary on the new ledgers. No automatic rollout,
   production switch or object cleanup is performed by these tools.
