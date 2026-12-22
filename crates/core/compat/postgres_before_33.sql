-- PostgreSQL ->> decodes even unrelated JSON strings and rejects escaped NUL.
-- Move only candidate arrays. Mask NUL in the metadata projection only: the
-- original JSON element, including literal backslashes, is the stored payload.
-- Updating counts and inserting entries in one statement makes retries safe.
WITH legacy AS (
    UPDATE conversations SET item_count=json_array_length(items::json)
    WHERE item_count IS NULL AND strpos(items, E'\\u0000') > 0
    RETURNING id, items
), elements AS (
    SELECT c.id, j.ord-1 AS position, j.value::text AS payload,
           replace(j.value::text, E'\\u0000', E'\\uFFFD')::json AS metadata
    FROM legacy c CROSS JOIN LATERAL json_array_elements(c.items::json) WITH ORDINALITY AS j(value,ord)
), indexed AS (
    SELECT *, metadata->>'type' AS kind,
           count(*) FILTER (WHERE metadata->>'type'='user') OVER (PARTITION BY id ORDER BY position) AS users
    FROM elements
)
INSERT INTO conversation_entries(conversation_id,stream,position,payload,turn_number,checkpoint_offset,run_id)
SELECT id,'items',position,payload,
       CASE WHEN kind='user' THEN users-1 END,
       CASE WHEN kind='compacted' THEN (metadata->'checkpoint'->>'covered_until')::BIGINT END,
       CASE WHEN kind='subagent' THEN metadata->'run'->>'id' END
FROM indexed
