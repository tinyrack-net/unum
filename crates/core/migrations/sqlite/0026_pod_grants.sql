-- Retire legacy grants and cached results, leaving source, history and private data intact.
UPDATE pods SET capsule_names=0,feed_state='{}',revision=revision+1
    WHERE capsule_names<>0 OR feed_state<>'{}';
ALTER TABLE pods ADD COLUMN internet BIGINT NOT NULL DEFAULT 0 CHECK (internet IN (0,1));
ALTER TABLE pods ADD COLUMN capsule_tool TEXT;
ALTER TABLE pods ADD COLUMN capsule_digest TEXT CHECK (
    (capsule_tool IS NULL AND capsule_digest IS NULL) OR
    (capsule_tool IS NOT NULL AND capsule_digest IS NOT NULL AND browser=0 AND internet=0)
);
