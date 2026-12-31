-- Ordered suggestions only. Never overwrite the protocol/browser binding in secrets.origin.
CREATE TABLE secret_origins (
    secret_id TEXT NOT NULL REFERENCES secrets(id) ON DELETE CASCADE,
    ordinal   BIGINT NOT NULL CHECK (ordinal >= 0),
    origin    TEXT NOT NULL CHECK (origin <> ''),
    PRIMARY KEY (secret_id, ordinal)
);

INSERT INTO secret_origins (secret_id, ordinal, origin)
SELECT id, 0, origin FROM secrets WHERE kind <> 'browser_state' AND origin <> '';
