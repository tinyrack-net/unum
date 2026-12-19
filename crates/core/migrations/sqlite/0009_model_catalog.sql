-- What the server learned about each model of a provider connection: the
-- context window the provider reports and whether it accepts images. Keyed
-- by provider, endpoint binding and model ID (LlmClient::window_key).
CREATE TABLE model_catalog (
    key         TEXT PRIMARY KEY,
    window_size BIGINT,
    vision      BIGINT,
    updated_at  BIGINT NOT NULL
);
-- The context usage last reported for a conversation (JSON), so a client
-- that opens it sees the meter before the next turn.
ALTER TABLE conversations ADD COLUMN usage TEXT;
