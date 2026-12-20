CREATE INDEX conversations_interrupted ON conversations (id)
    WHERE running <> 0 AND archived_at IS NULL;
CREATE INDEX conversations_recent ON conversations (updated_at DESC, created_at DESC, id)
    WHERE archived_at IS NULL AND scheduled = 0;
CREATE INDEX conversations_project_active ON conversations (project_id, updated_at DESC, created_at DESC, id)
    WHERE archived_at IS NULL AND scheduled = 0;
ALTER TABLE conversations ADD COLUMN unread BIGINT NOT NULL DEFAULT 0;
UPDATE conversations SET unread=1 WHERE activity IS NOT NULL AND json_extract(activity,'$.result_seq') > json_extract(activity,'$.read_seq');
CREATE INDEX conversations_attention ON conversations (id)
    WHERE archived_at IS NULL AND scheduled=0 AND (running<>0 OR unread<>0);
