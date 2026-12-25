-- Agent-written files that have not been sent. Unlike pending uploads and staged
-- outputs they stay readable by ID and are never swept. "authored" marks text
-- written entirely by the agent, never a copy of a user or environment file.
ALTER TABLE attachments ADD COLUMN draft BIGINT NOT NULL DEFAULT 0;
ALTER TABLE attachments ADD COLUMN authored BIGINT NOT NULL DEFAULT 0;
