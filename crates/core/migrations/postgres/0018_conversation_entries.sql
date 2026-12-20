-- NULL counts identify untouched legacy JSON arrays. The first save moves
-- both streams and clears the arrays atomically, including for empty chats.
ALTER TABLE conversations ADD COLUMN history_count BIGINT;
ALTER TABLE conversations ADD COLUMN item_count BIGINT;
CREATE TABLE conversation_entries (
    conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
    stream TEXT NOT NULL CHECK (stream IN ('history', 'items')),
    position BIGINT NOT NULL CHECK (position >= 0),
    payload TEXT NOT NULL,
    turn_number BIGINT,
    checkpoint_offset BIGINT,
    run_id TEXT,
    PRIMARY KEY (conversation_id, stream, position)
);
CREATE INDEX conversation_turns ON conversation_entries (conversation_id, position DESC)
    WHERE turn_number IS NOT NULL;
CREATE INDEX conversation_checkpoints ON conversation_entries (conversation_id, position DESC)
    WHERE checkpoint_offset IS NOT NULL;
CREATE INDEX conversation_inspectors ON conversation_entries (conversation_id,run_id)
    WHERE run_id IS NOT NULL;
