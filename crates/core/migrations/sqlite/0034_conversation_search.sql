-- Lowercased user/assistant text of transcript items; '' for anything else.
-- NULL marks items written before this column, filled in the background.
ALTER TABLE conversation_entries ADD COLUMN search_text TEXT;
-- Trigram index row. Stored explicitly: implicit rowids may change on VACUUM.
ALTER TABLE conversation_entries ADD COLUMN search_id INTEGER;
CREATE INDEX conversation_entries_unindexed ON conversation_entries (conversation_id, position)
    WHERE stream = 'items' AND search_text IS NULL;
CREATE INDEX conversation_entries_search ON conversation_entries (search_id);
CREATE VIRTUAL TABLE conversation_search USING fts5(
    search_text, content = '', contentless_delete = 1, tokenize = 'trigram case_sensitive 1'
);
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
