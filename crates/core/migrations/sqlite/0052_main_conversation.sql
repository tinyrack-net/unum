-- Existing chats named Unum are ordinary conversations, not candidates for promotion.
ALTER TABLE conversations ADD COLUMN is_main BIGINT NOT NULL DEFAULT 0
    CHECK (is_main = 0 OR (is_main = 1 AND title = 'Unum' AND project_id IS NULL
        AND scheduled = 0 AND archived_at IS NULL));
CREATE UNIQUE INDEX conversations_main ON conversations(owner_id) WHERE is_main = 1;

INSERT INTO conversations(id, owner_id, title, is_main, created_at, updated_at)
SELECT lower(hex(randomblob(4)) || '-' || hex(randomblob(2)) || '-4' || substr(hex(randomblob(2)),2)
    || '-' || substr('89ab',1+(random() & 3),1) || substr(hex(randomblob(2)),2) || '-' || hex(randomblob(6))),
    id, 'Unum', 1, unixepoch(), unixepoch() FROM accounts;

CREATE TRIGGER accounts_main AFTER INSERT ON accounts BEGIN
    INSERT INTO conversations(id, owner_id, title, is_main, created_at, updated_at)
    VALUES (lower(hex(randomblob(4)) || '-' || hex(randomblob(2)) || '-4' || substr(hex(randomblob(2)),2)
    || '-' || substr('89ab',1+(random() & 3),1) || substr(hex(randomblob(2)),2) || '-' || hex(randomblob(6))),
    NEW.id, 'Unum', 1, unixepoch(), unixepoch());
END;
