-- Preserve existing pairings and their account ownership.
UPDATE environments SET record = (record::jsonb - 'provider')::text;
DROP TABLE registry_imports;
