-- Move every remaining JSON-array conversation into conversation_entries and
-- drop the arrays. Turn numbers, checkpoint offsets and run ids match what
-- entries.rs writes for the same items.
INSERT INTO conversation_entries(conversation_id,stream,position,payload,turn_number,checkpoint_offset,run_id)
SELECT c.id,'history',CAST(j.key AS INTEGER),j.value,NULL,NULL,NULL
FROM conversations c, json_each(c.history) j
WHERE c.history_count IS NULL;

INSERT INTO conversation_entries(conversation_id,stream,position,payload,turn_number,checkpoint_offset,run_id)
SELECT id,'items',position,payload,
    CASE WHEN kind='user' THEN users-1 END,
    CASE WHEN kind='compacted' THEN json_extract(payload,'$.checkpoint.covered_until') END,
    CASE WHEN kind='subagent' THEN json_extract(payload,'$.run.id') END
FROM (
    SELECT c.id,CAST(j.key AS INTEGER) AS position,j.value AS payload,
        json_extract(j.value,'$.type') AS kind,
        SUM(CASE WHEN json_extract(j.value,'$.type')='user' THEN 1 ELSE 0 END)
            OVER (PARTITION BY c.id ORDER BY CAST(j.key AS INTEGER) ROWS UNBOUNDED PRECEDING) AS users
    FROM conversations c, json_each(c.items) j
    WHERE c.item_count IS NULL
);

-- SQLite cannot make an existing column NOT NULL; replace both counts.
ALTER TABLE conversations ADD COLUMN history_len BIGINT NOT NULL DEFAULT 0;
ALTER TABLE conversations ADD COLUMN item_len BIGINT NOT NULL DEFAULT 0;
UPDATE conversations SET
    history_len=COALESCE(history_count,json_array_length(history)),
    item_len=COALESCE(item_count,json_array_length(items));
ALTER TABLE conversations DROP COLUMN history_count;
ALTER TABLE conversations DROP COLUMN item_count;
ALTER TABLE conversations DROP COLUMN history;
ALTER TABLE conversations DROP COLUMN items;
ALTER TABLE conversations RENAME COLUMN history_len TO history_count;
ALTER TABLE conversations RENAME COLUMN item_len TO item_count;

