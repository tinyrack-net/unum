-- Search correctness uses LIKE; the optional trigram index is not a prerequisite.
ALTER TABLE conversation_entries ADD COLUMN search_text TEXT;
CREATE INDEX conversation_entries_unindexed ON conversation_entries (conversation_id, position)
    WHERE stream = 'items' AND search_text IS NULL;
