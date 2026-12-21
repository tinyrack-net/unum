-- Move every remaining JSON-array conversation into conversation_entries and
-- drop the arrays. Turn numbers, checkpoint offsets and run ids match what
-- entries.rs writes for the same items.
INSERT INTO conversation_entries(conversation_id,stream,position,payload,turn_number,checkpoint_offset,run_id)
SELECT c.id,'history',j.ord-1,j.value::text,NULL,NULL,NULL
FROM conversations c CROSS JOIN LATERAL json_array_elements(c.history::json) WITH ORDINALITY AS j(value,ord)
WHERE c.history_count IS NULL;

INSERT INTO conversation_entries(conversation_id,stream,position,payload,turn_number,checkpoint_offset,run_id)
SELECT id,'items',position,payload,
    CASE WHEN kind='user' THEN users-1 END,
    CASE WHEN kind='compacted' THEN (payload::json->'checkpoint'->>'covered_until')::BIGINT END,
    CASE WHEN kind='subagent' THEN payload::json->'run'->>'id' END
FROM (
    SELECT c.id,j.ord-1 AS position,j.value::text AS payload,j.value->>'type' AS kind,
        SUM(CASE WHEN j.value->>'type'='user' THEN 1 ELSE 0 END)
            OVER (PARTITION BY c.id ORDER BY j.ord ROWS UNBOUNDED PRECEDING) AS users
    FROM conversations c CROSS JOIN LATERAL json_array_elements(c.items::json) WITH ORDINALITY AS j(value,ord)
    WHERE c.item_count IS NULL
) moved;

UPDATE conversations SET
    history_count=COALESCE(history_count,json_array_length(history::json)),
    item_count=COALESCE(item_count,json_array_length(items::json));
ALTER TABLE conversations ALTER COLUMN history_count SET DEFAULT 0;
ALTER TABLE conversations ALTER COLUMN history_count SET NOT NULL;
ALTER TABLE conversations ALTER COLUMN item_count SET DEFAULT 0;
ALTER TABLE conversations ALTER COLUMN item_count SET NOT NULL;
ALTER TABLE conversations DROP COLUMN history;
ALTER TABLE conversations DROP COLUMN items;

