-- Sealed secrets. `sealed` holds every field value as one sealed JSON
-- object; `fields` lists the field names only.
CREATE TABLE secrets (
    id            TEXT PRIMARY KEY,
    kind          TEXT NOT NULL,
    name          TEXT NOT NULL,
    origin        TEXT NOT NULL,
    fields        TEXT NOT NULL,
    sealed        BYTEA NOT NULL,
    created_at    BIGINT NOT NULL,
    updated_at    BIGINT NOT NULL,
    last_used_at  BIGINT
);

-- Every use of a secret, for the activity log. Never the value.
CREATE TABLE secret_uses (
    id         BIGSERIAL PRIMARY KEY,
    secret_id  TEXT NOT NULL,
    purpose    TEXT NOT NULL,
    target     TEXT NOT NULL,
    at         BIGINT NOT NULL
);
CREATE INDEX secret_uses_secret ON secret_uses (secret_id, at DESC);
