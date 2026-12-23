-- Keep globally unique conversation IDs for existing references. The composite
-- key additionally prevents children from pointing across account boundaries.
ALTER TABLE conversations ADD COLUMN owner_id TEXT NOT NULL DEFAULT '00000000-0000-4000-8000-000000000001' REFERENCES accounts(id);
ALTER TABLE conversations ALTER COLUMN owner_id DROP DEFAULT;
CREATE UNIQUE INDEX conversations_owner_id ON conversations(owner_id,id);
DROP INDEX conversations_recent;
DROP INDEX conversations_project_active;
DROP INDEX conversations_archived;
DROP INDEX conversations_attention;
CREATE INDEX conversations_recent ON conversations(owner_id,updated_at DESC,created_at DESC,id)
    WHERE archived_at IS NULL AND scheduled=0;
CREATE INDEX conversations_project_active ON conversations(owner_id,project_id,updated_at DESC,created_at DESC,id)
    WHERE archived_at IS NULL AND scheduled=0;
CREATE INDEX conversations_archived ON conversations(owner_id,archived_at DESC,id) WHERE archived_at IS NOT NULL;
CREATE INDEX conversations_attention ON conversations(owner_id,id)
    WHERE archived_at IS NULL AND scheduled=0 AND (running<>0 OR unread<>0);

ALTER TABLE archive_retention RENAME TO legacy_archive_retention;
CREATE TABLE archive_retention (
    owner_id TEXT PRIMARY KEY NOT NULL REFERENCES accounts(id),
    days BIGINT NOT NULL CHECK (days IN (0, 7, 30, 90, 180, 365))
);
INSERT INTO archive_retention SELECT '00000000-0000-4000-8000-000000000001', days FROM legacy_archive_retention;
DROP TABLE legacy_archive_retention;

ALTER TABLE conversation_queues ADD COLUMN owner_id TEXT NOT NULL DEFAULT '00000000-0000-4000-8000-000000000001';
ALTER TABLE conversation_queues ALTER COLUMN owner_id DROP DEFAULT;
ALTER TABLE conversation_queues DROP CONSTRAINT conversation_queues_conversation_id_fkey;
ALTER TABLE conversation_queues ADD FOREIGN KEY(owner_id,conversation_id) REFERENCES conversations(owner_id,id) ON DELETE CASCADE;
ALTER TABLE queue_receipts ADD COLUMN owner_id TEXT NOT NULL DEFAULT '00000000-0000-4000-8000-000000000001';
ALTER TABLE queue_receipts ALTER COLUMN owner_id DROP DEFAULT;
ALTER TABLE queue_receipts DROP CONSTRAINT queue_receipts_conversation_id_fkey;
ALTER TABLE queue_receipts ADD FOREIGN KEY(owner_id,conversation_id) REFERENCES conversations(owner_id,id) ON DELETE CASCADE;
ALTER TABLE conversation_entries ADD COLUMN owner_id TEXT NOT NULL DEFAULT '00000000-0000-4000-8000-000000000001';
ALTER TABLE conversation_entries ALTER COLUMN owner_id DROP DEFAULT;
ALTER TABLE conversation_entries DROP CONSTRAINT conversation_entries_conversation_id_fkey;
ALTER TABLE conversation_entries ADD FOREIGN KEY(owner_id,conversation_id) REFERENCES conversations(owner_id,id) ON DELETE CASCADE;
