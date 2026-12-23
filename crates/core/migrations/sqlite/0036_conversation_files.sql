-- Only inherited access needs a new row. Original deliveries remain the source
-- of truth for publication, including files whose original chat was deleted.
CREATE TABLE conversation_files (
    conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
    file_id TEXT NOT NULL REFERENCES attachments(id) ON DELETE CASCADE,
    PRIMARY KEY (conversation_id, file_id)
);
CREATE INDEX conversation_files_file ON conversation_files(file_id);
CREATE VIEW conversation_file_access AS
    SELECT conversation_id, id AS file_id FROM attachments WHERE conversation_id IS NOT NULL
    UNION ALL SELECT conversation_id, file_id FROM conversation_files;
