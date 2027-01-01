-- Never silently discard stored app data on first startup. The operator
-- must review and retire non-empty legacy storage on a separate copy first.
DO $$
BEGIN
    IF EXISTS (SELECT FROM information_schema.columns WHERE table_schema='public'
               AND table_name='capsule_projects' AND column_name='storage') THEN
        IF EXISTS (SELECT FROM capsule_projects WHERE storage::jsonb <> '{}'::jsonb
                   OR db_image <> '' OR feed_state::jsonb <> '{}'::jsonb) THEN
            RAISE EXCEPTION 'Legacy capsule data requires an explicit offline cutover';
        END IF;
    END IF;
    IF EXISTS (SELECT FROM settings WHERE key LIKE 'capsule-data:%') THEN
        RAISE EXCEPTION 'Legacy capsule account data requires an explicit offline cutover';
    END IF;
END $$;
ALTER TABLE capsule_projects DROP COLUMN IF EXISTS storage, DROP COLUMN IF EXISTS generation,
    DROP COLUMN IF EXISTS db_image, DROP COLUMN IF EXISTS feed_state,
    DROP COLUMN IF EXISTS capsule_names, DROP COLUMN IF EXISTS capsule_tool, DROP COLUMN IF EXISTS capsule_digest;
DROP TABLE IF EXISTS capsule_imports;
DELETE FROM settings WHERE key LIKE 'capsule-account:%';
-- Refresh outcomes, including sign-in URLs, belong only to the active process.
DROP TABLE IF EXISTS capsule_refreshes;
