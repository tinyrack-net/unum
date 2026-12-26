-- A credential of an unsaved connection. Hidden from the Vault list, and
-- removed after a restart unless a saved connection already uses it.
ALTER TABLE secrets ADD COLUMN draft BIGINT NOT NULL DEFAULT 0;
