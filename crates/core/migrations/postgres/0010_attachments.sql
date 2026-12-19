-- Files a user sends with a message. The bytes live in object storage under
-- unum/attachments/<id>; this row is the metadata. `conversation_id` is set
-- when the message is sent; rows without one are pending uploads and expire.
CREATE TABLE attachments (
    id              TEXT PRIMARY KEY,
    conversation_id TEXT,
    name            TEXT NOT NULL,
    mime            TEXT NOT NULL,
    size            BIGINT NOT NULL,
    width           BIGINT,
    height          BIGINT,
    created_at      BIGINT NOT NULL
);
CREATE INDEX attachments_conversation ON attachments (conversation_id);
