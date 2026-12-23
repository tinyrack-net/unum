-- Rows written before accounts belong to the original administrator.
ALTER TABLE secrets ADD COLUMN owner_id TEXT NOT NULL DEFAULT '00000000-0000-4000-8000-000000000001';
ALTER TABLE secret_uses ADD COLUMN owner_id TEXT NOT NULL DEFAULT '00000000-0000-4000-8000-000000000001';
CREATE INDEX secrets_owner_name ON secrets (owner_id, name);
CREATE INDEX secrets_owner_origin ON secrets (owner_id, kind, origin, updated_at DESC);
DROP INDEX secret_uses_secret;
CREATE INDEX secret_uses_owner_secret ON secret_uses (owner_id, secret_id, at DESC);
