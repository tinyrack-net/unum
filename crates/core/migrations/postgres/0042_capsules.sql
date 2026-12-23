-- The 0030 table renames retained the original constraint names.
ALTER TABLE capsule_history DROP CONSTRAINT pod_history_id_fkey, DROP CONSTRAINT pod_history_pkey;
ALTER TABLE capsule_projects DROP CONSTRAINT pods_pkey;
ALTER TABLE capsule_ids DROP CONSTRAINT pod_ids_pkey;
ALTER TABLE capsule_imports DROP CONSTRAINT capsule_imports_pkey;

-- Backfill the primary account without allowing implicit owners on new rows.
ALTER TABLE capsule_projects ADD COLUMN owner_id TEXT NOT NULL DEFAULT '00000000-0000-4000-8000-000000000001' REFERENCES accounts(id);
ALTER TABLE capsule_ids ADD COLUMN owner_id TEXT NOT NULL DEFAULT '00000000-0000-4000-8000-000000000001' REFERENCES accounts(id);
ALTER TABLE capsule_imports ADD COLUMN owner_id TEXT NOT NULL DEFAULT '00000000-0000-4000-8000-000000000001' REFERENCES accounts(id);
ALTER TABLE capsule_history ADD COLUMN owner_id TEXT NOT NULL DEFAULT '00000000-0000-4000-8000-000000000001';
ALTER TABLE capsule_projects ALTER COLUMN owner_id DROP DEFAULT, ADD PRIMARY KEY (owner_id, id);
ALTER TABLE capsule_ids ALTER COLUMN owner_id DROP DEFAULT, ADD PRIMARY KEY (owner_id, id);
ALTER TABLE capsule_imports ALTER COLUMN owner_id DROP DEFAULT, ADD PRIMARY KEY (owner_id, name);
ALTER TABLE capsule_history ALTER COLUMN owner_id DROP DEFAULT, ADD PRIMARY KEY (owner_id, id, revision),
    ADD FOREIGN KEY (owner_id, id) REFERENCES capsule_projects(owner_id, id) ON DELETE CASCADE;
