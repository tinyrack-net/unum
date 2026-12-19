-- Original transfer belongs to attachments; resends reference the same bytes.
ALTER TABLE attachments ADD COLUMN kept BIGINT NOT NULL DEFAULT 0;
ALTER TABLE attachments ADD COLUMN removal TEXT NOT NULL DEFAULT '';
ALTER TABLE attachments ADD COLUMN purged BIGINT NOT NULL DEFAULT 0;
CREATE TABLE file_retention (singleton BIGINT PRIMARY KEY CHECK (singleton = 1), days BIGINT NOT NULL);
INSERT INTO file_retention VALUES (1, 0);
CREATE TABLE file_resends (
    id TEXT PRIMARY KEY, file_id TEXT NOT NULL REFERENCES attachments(id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL, sent_at BIGINT NOT NULL
);
CREATE INDEX file_resends_latest ON file_resends(file_id, sent_at);
CREATE VIEW file_transfers AS
    SELECT id AS transfer_id, id AS file_id, conversation_id, created_at AS sent_at, origin
    FROM attachments WHERE conversation_id IS NOT NULL
    UNION ALL SELECT id, file_id, conversation_id, sent_at, 'assistant' FROM file_resends;
