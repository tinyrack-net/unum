-- Private connector keys are not suggestion data. Preserve the registration
-- of existing connections and profiles without touching sealed material.
CREATE TABLE connector_registrations (
    secret_id TEXT PRIMARY KEY REFERENCES secrets(id) ON DELETE CASCADE,
    registration TEXT NOT NULL CHECK (registration <> '')
);
INSERT INTO connector_registrations (secret_id, registration)
SELECT id, origin FROM secrets WHERE origin <> '';
CREATE INDEX connector_registration_key ON connector_registrations (registration);
DROP INDEX secrets_owner_origin;
ALTER TABLE secrets DROP COLUMN origin;
