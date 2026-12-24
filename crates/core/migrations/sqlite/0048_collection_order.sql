-- Merge ordered original and resend streams without a full timeline sort.
CREATE INDEX attachments_timeline ON attachments(owner_id,created_at DESC,id DESC)
    WHERE conversation_id IS NOT NULL AND removal='';
CREATE INDEX resends_timeline ON file_resends(owner_id,sent_at DESC,id DESC);
CREATE INDEX scheduled_tasks_timeline ON scheduled_tasks(owner_id,created_at DESC,id DESC);
