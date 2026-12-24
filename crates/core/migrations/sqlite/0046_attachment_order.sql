-- Occurrences, not grants. Retain repeats so replacing one position can
-- promote a later occurrence without reading the retained transcript.
CREATE TABLE conversation_attachment_order (
    owner_id TEXT NOT NULL, conversation_id TEXT NOT NULL,
    position BIGINT NOT NULL, slot BIGINT NOT NULL, file_id TEXT NOT NULL,
    PRIMARY KEY(owner_id,conversation_id,position,slot),
    FOREIGN KEY(owner_id,conversation_id) REFERENCES conversations(owner_id,id) ON DELETE CASCADE
);

INSERT INTO conversation_attachment_order(owner_id,conversation_id,position,slot,file_id)
SELECT e.owner_id,e.conversation_id,e.position,f.key,lower(json_extract(f.value,'$.id'))
FROM conversation_entries e, json_each(
    CASE WHEN json_valid(e.payload) THEN CASE json_extract(e.payload,'$.type')
        WHEN 'user' THEN json_extract(e.payload,'$.attachments')
        WHEN 'assistant_attachment' THEN json_array(json_extract(e.payload,'$.file'))
    END END
) f
WHERE e.stream='items' AND f.type='object' AND json_extract(f.value,'$.id') IS NOT NULL;
