-- Preserve existing pairings and their account ownership.
UPDATE environments SET record = json_remove(record, '$.provider');
DROP TABLE registry_imports;
