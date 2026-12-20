ALTER TABLE conversations ADD COLUMN archived_at BIGINT;
CREATE INDEX conversations_archived ON conversations (archived_at DESC, id)
    WHERE archived_at IS NOT NULL;
CREATE TABLE archive_retention (
    singleton BIGINT PRIMARY KEY CHECK (singleton = 1),
    days BIGINT NOT NULL CHECK (days IN (0, 7, 30, 90, 180, 365))
);
INSERT INTO archive_retention VALUES (1, 0);
