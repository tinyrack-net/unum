-- Installation-only, never a user credential. The pair is published atomically.
CREATE TABLE vault_connect_keys (
    slot BIGINT PRIMARY KEY NOT NULL CHECK (slot = 1),
    sealed BYTEA NOT NULL CHECK (length(sealed) = 93)
);
