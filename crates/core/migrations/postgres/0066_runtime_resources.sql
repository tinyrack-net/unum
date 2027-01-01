-- Global, append-only policy history. The highest revision is the live snapshot.
CREATE TABLE runtime_resource_history (
    revision BIGINT PRIMARY KEY NOT NULL CHECK (revision > 0),
    occurred_at BIGINT NOT NULL,
    actor_id TEXT NOT NULL REFERENCES accounts(id),
    values_json TEXT NOT NULL
);
