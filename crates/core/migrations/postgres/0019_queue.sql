CREATE TABLE conversation_queues (
    conversation_id TEXT PRIMARY KEY REFERENCES conversations(id) ON DELETE CASCADE,
    revision BIGINT NOT NULL,
    paused BIGINT NOT NULL,
    pending TEXT NOT NULL
);
-- Keep only receipts after promotion/removal, not deleted message bodies.
CREATE TABLE queue_receipts (
    conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
    id TEXT NOT NULL,
    digest TEXT NOT NULL,
    PRIMARY KEY (conversation_id, id)
);
-- Reserved uploads are neither expiring drafts nor visible to the agent.
ALTER TABLE attachments ADD COLUMN queued_for TEXT REFERENCES conversations(id) ON DELETE SET NULL;
CREATE INDEX attachments_queued ON attachments(queued_for) WHERE queued_for IS NOT NULL;
