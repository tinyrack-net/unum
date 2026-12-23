-- Keep globally unique conversation IDs for existing references. The composite
-- key additionally prevents children from pointing across account boundaries.
-- SQLite cannot add a non-null REFERENCES column with a populated parent
-- and foreign_keys enabled. Backfill before enforcing required ownership.
ALTER TABLE conversations ADD COLUMN owner_id TEXT REFERENCES accounts(id);
UPDATE conversations SET owner_id='00000000-0000-4000-8000-000000000001';
CREATE TRIGGER conversations_require_owner BEFORE INSERT ON conversations
WHEN NEW.owner_id IS NULL BEGIN SELECT RAISE(ABORT,'owner required'); END;
CREATE TRIGGER conversations_keep_owner BEFORE UPDATE OF owner_id ON conversations
WHEN NEW.owner_id IS NULL BEGIN SELECT RAISE(ABORT,'owner required'); END;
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

ALTER TABLE conversation_queues RENAME TO legacy_conversation_queues;
CREATE TABLE conversation_queues (
    conversation_id TEXT PRIMARY KEY,
    revision BIGINT NOT NULL,
    paused BIGINT NOT NULL,
    pending TEXT NOT NULL,
    owner_id TEXT NOT NULL,
    FOREIGN KEY(owner_id,conversation_id) REFERENCES conversations(owner_id,id) ON DELETE CASCADE
);
INSERT INTO conversation_queues SELECT *, '00000000-0000-4000-8000-000000000001' FROM legacy_conversation_queues;
DROP TABLE legacy_conversation_queues;
ALTER TABLE queue_receipts RENAME TO legacy_queue_receipts;
CREATE TABLE queue_receipts (
    conversation_id TEXT NOT NULL,
    id TEXT NOT NULL,
    digest TEXT NOT NULL,
    owner_id TEXT NOT NULL,
    PRIMARY KEY (conversation_id, id),
    FOREIGN KEY(owner_id,conversation_id) REFERENCES conversations(owner_id,id) ON DELETE CASCADE
);
INSERT INTO queue_receipts SELECT *, '00000000-0000-4000-8000-000000000001' FROM legacy_queue_receipts;
DROP TABLE legacy_queue_receipts;
ALTER TABLE conversation_entries RENAME TO legacy_conversation_entries;
CREATE TABLE conversation_entries (
    conversation_id TEXT NOT NULL,
    stream TEXT NOT NULL CHECK (stream IN ('history', 'items')),
    position BIGINT NOT NULL CHECK (position >= 0),
    payload TEXT NOT NULL,
    turn_number BIGINT,
    checkpoint_offset BIGINT,
    run_id TEXT,
    search_text TEXT,
    search_id INTEGER,
    owner_id TEXT NOT NULL,
    PRIMARY KEY (conversation_id, stream, position),
    FOREIGN KEY(owner_id,conversation_id) REFERENCES conversations(owner_id,id) ON DELETE CASCADE
);
INSERT INTO conversation_entries SELECT *, '00000000-0000-4000-8000-000000000001' FROM legacy_conversation_entries;
DROP TABLE legacy_conversation_entries;

-- Preserve FTS row IDs. Reinstall triggers only after copying the entries.
CREATE INDEX conversation_turns ON conversation_entries (conversation_id, position DESC)
    WHERE turn_number IS NOT NULL;
CREATE INDEX conversation_checkpoints ON conversation_entries (conversation_id, position DESC)
    WHERE checkpoint_offset IS NOT NULL;
CREATE INDEX conversation_inspectors ON conversation_entries (conversation_id,run_id)
    WHERE run_id IS NOT NULL;
CREATE INDEX conversation_entries_unindexed ON conversation_entries (conversation_id, position)
    WHERE stream = 'items' AND search_text IS NULL;
CREATE INDEX conversation_entries_search ON conversation_entries (search_id);
CREATE TRIGGER conversation_search_insert AFTER INSERT ON conversation_entries
WHEN NEW.search_text <> '' BEGIN
    INSERT INTO conversation_search(search_text) VALUES (NEW.search_text);
    UPDATE conversation_entries SET search_id = last_insert_rowid()
        WHERE conversation_id = NEW.conversation_id AND stream = NEW.stream AND position = NEW.position;
END;
CREATE TRIGGER conversation_search_update AFTER UPDATE OF search_text ON conversation_entries
WHEN OLD.search_text IS NOT NEW.search_text BEGIN
    DELETE FROM conversation_search WHERE rowid = OLD.search_id;
    UPDATE conversation_entries SET search_id = NULL
        WHERE conversation_id = NEW.conversation_id AND stream = NEW.stream AND position = NEW.position;
    INSERT INTO conversation_search(search_text) SELECT NEW.search_text WHERE NEW.search_text <> '';
    UPDATE conversation_entries SET search_id = last_insert_rowid()
        WHERE NEW.search_text <> ''
        AND conversation_id = NEW.conversation_id AND stream = NEW.stream AND position = NEW.position;
END;
CREATE TRIGGER conversation_search_delete AFTER DELETE ON conversation_entries
WHEN OLD.search_id IS NOT NULL BEGIN
    DELETE FROM conversation_search WHERE rowid = OLD.search_id;
END;
