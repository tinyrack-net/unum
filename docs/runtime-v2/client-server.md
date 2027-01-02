# PostgreSQL deployment and recovery

Use the [installation and backup procedure](../../README.md#storage-options).
The server expects one database with three SQLx histories. The schema names
are not security principals. Preserve the external Vault key and object store
with the database. Never expose a database connection to capsule code.

For installations predating the baseline, stop before rollout and follow the
[offline checks](../../tools/rebaseline/README.md). Version numbers alone do
not establish schema equivalence. Never apply an earlier binary to a new ledger.
