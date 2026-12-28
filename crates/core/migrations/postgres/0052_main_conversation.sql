-- Existing chats named Unum are ordinary conversations, not candidates for promotion.
ALTER TABLE conversations ADD COLUMN is_main BIGINT NOT NULL DEFAULT 0
    CHECK (is_main = 0 OR (is_main = 1 AND title = 'Unum' AND project_id IS NULL
        AND scheduled = 0 AND archived_at IS NULL));
CREATE UNIQUE INDEX conversations_main ON conversations(owner_id) WHERE is_main = 1;

INSERT INTO conversations(id, owner_id, title, is_main, created_at, updated_at)
SELECT gen_random_uuid()::text, id, 'Unum', 1, floor(extract(epoch FROM now())), floor(extract(epoch FROM now()))
FROM accounts;

CREATE FUNCTION create_main_conversation() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO conversations(id, owner_id, title, is_main, created_at, updated_at)
    VALUES (gen_random_uuid()::text, NEW.id, 'Unum', 1, floor(extract(epoch FROM now())), floor(extract(epoch FROM now())));
    RETURN NEW;
END;
$$;
CREATE TRIGGER accounts_main AFTER INSERT ON accounts
    FOR EACH ROW EXECUTE FUNCTION create_main_conversation();
