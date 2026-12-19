ALTER TABLE attachments ADD COLUMN origin TEXT NOT NULL DEFAULT 'user' CHECK (origin IN ('user', 'assistant'));
ALTER TABLE attachments ADD COLUMN metadata TEXT NOT NULL DEFAULT '{}';
UPDATE attachments SET metadata = json_build_object('width', width, 'height', height)::text
WHERE width IS NOT NULL OR height IS NOT NULL;
ALTER TABLE attachments DROP COLUMN width;
ALTER TABLE attachments DROP COLUMN height;
