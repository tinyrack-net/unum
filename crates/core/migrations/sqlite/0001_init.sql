-- Server settings: one row per key, JSON values.
CREATE TABLE settings (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

-- Signed-in apps and browsers.
CREATE TABLE sessions (
    id          TEXT PRIMARY KEY,
    name        TEXT NOT NULL,
    token_hash  TEXT NOT NULL UNIQUE,
    created_at  BIGINT NOT NULL,
    last_seen   BIGINT NOT NULL
);

-- Conversations. `history` is the model-facing message list and `items`
-- the client transcript, both JSON. A conversation is written as a whole.
CREATE TABLE conversations (
    id          TEXT PRIMARY KEY,
    title       TEXT NOT NULL,
    created_at  BIGINT NOT NULL,
    updated_at  BIGINT NOT NULL,
    history     TEXT NOT NULL,
    items       TEXT NOT NULL
);
CREATE INDEX conversations_updated ON conversations (updated_at DESC);
