-- Bind even an empty installation to its first master key, independently of Connect consent.
CREATE TABLE vault_master_key_check (
    slot BIGINT PRIMARY KEY CHECK (slot = 1),
    sealed BYTEA NOT NULL
);
