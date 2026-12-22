-- Lowercased user/assistant text of transcript items; '' for anything else.
-- NULL marks items written before this column, filled in the background.
CREATE EXTENSION IF NOT EXISTS pg_trgm;
ALTER TABLE conversation_entries ADD COLUMN search_text TEXT;
CREATE INDEX conversation_entries_unindexed ON conversation_entries (conversation_id, position)
    WHERE stream = 'items' AND search_text IS NULL;
CREATE INDEX conversation_search ON conversation_entries USING gin (search_text gin_trgm_ops)
    WHERE search_text <> '';
