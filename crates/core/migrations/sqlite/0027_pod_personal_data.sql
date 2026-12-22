-- Never promote a single-function grant to general personal access.
UPDATE pods SET capsule_tool=NULL,capsule_digest=NULL,revision=revision+1 WHERE capsule_tool IS NOT NULL;
ALTER TABLE pods ADD COLUMN personal_data BIGINT NOT NULL DEFAULT 0 CHECK (personal_data IN (0,1));
