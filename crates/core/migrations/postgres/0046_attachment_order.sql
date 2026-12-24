-- Occurrences, not grants. Retain repeats so replacing one position can
-- promote a later occurrence without reading the retained transcript.
CREATE TABLE conversation_attachment_order (
    owner_id TEXT NOT NULL, conversation_id TEXT NOT NULL,
    position BIGINT NOT NULL, slot BIGINT NOT NULL, file_id TEXT NOT NULL,
    PRIMARY KEY(owner_id,conversation_id,position,slot),
    FOREIGN KEY(owner_id,conversation_id) REFERENCES conversations(owner_id,id) ON DELETE CASCADE
);

-- PostgreSQL decodes unrelated strings during JSON extraction. Mask escaped
-- NUL only in this projection, never in the stored transcript.
WITH items AS (
    SELECT owner_id,conversation_id,position,replace(payload,E'\\u0000',E'\\uFFFD')::json AS item
    FROM conversation_entries WHERE stream='items'
)
INSERT INTO conversation_attachment_order(owner_id,conversation_id,position,slot,file_id)
SELECT e.owner_id,e.conversation_id,e.position,f.ord-1,lower(f.value->>'id')
FROM items e CROSS JOIN LATERAL json_array_elements(
    CASE e.item->>'type'
        WHEN 'user' THEN e.item->'attachments'
        WHEN 'assistant_attachment' THEN json_build_array(e.item->'file')
    END
) WITH ORDINALITY AS f(value,ord)
WHERE f.value->>'id' IS NOT NULL;
