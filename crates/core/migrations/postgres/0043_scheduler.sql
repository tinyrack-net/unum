ALTER TABLE scheduled_tasks ADD COLUMN owner_id TEXT NOT NULL DEFAULT '00000000-0000-4000-8000-000000000001' REFERENCES accounts(id);
ALTER TABLE scheduled_tasks ALTER COLUMN owner_id DROP DEFAULT;
ALTER TABLE scheduled_tasks ADD UNIQUE(owner_id,id);
ALTER TABLE scheduled_runs ADD COLUMN owner_id TEXT NOT NULL DEFAULT '00000000-0000-4000-8000-000000000001';
ALTER TABLE scheduled_runs ALTER COLUMN owner_id DROP DEFAULT;
ALTER TABLE scheduled_runs DROP CONSTRAINT scheduled_runs_task_id_fkey;
ALTER TABLE scheduled_runs ADD FOREIGN KEY(owner_id,task_id) REFERENCES scheduled_tasks(owner_id,id) ON DELETE CASCADE;
CREATE INDEX scheduled_queue ON scheduled_runs(scheduled_at) WHERE state='queued';
CREATE INDEX scheduled_owner_unread ON scheduled_runs(owner_id) WHERE unread=1;
DROP INDEX scheduled_unread;

ALTER TABLE scheduler_settings RENAME TO legacy_scheduler_settings;
CREATE TABLE scheduler_settings (
 owner_id TEXT PRIMARY KEY NOT NULL REFERENCES accounts(id),
 enabled BIGINT NOT NULL, access_mode TEXT NOT NULL
);
INSERT INTO scheduler_settings SELECT '00000000-0000-4000-8000-000000000001', enabled, access_mode FROM legacy_scheduler_settings;
DROP TABLE legacy_scheduler_settings;

-- History survives deletion of its conversation. Check the link when written.
CREATE TRIGGER scheduled_tasks_fixed_owner BEFORE UPDATE OF owner_id ON scheduled_tasks
FOR EACH ROW WHEN (NEW.owner_id <> OLD.owner_id) EXECUTE FUNCTION reject_owner_change();
CREATE TRIGGER scheduled_runs_fixed_owner BEFORE UPDATE OF owner_id ON scheduled_runs
FOR EACH ROW WHEN (NEW.owner_id <> OLD.owner_id) EXECUTE FUNCTION reject_owner_change();
CREATE FUNCTION scheduled_runs_conversation_owner() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.conversation IS NOT NULL THEN
        PERFORM 1 FROM conversations WHERE owner_id=NEW.owner_id AND id=NEW.conversation AND scheduled=1 FOR KEY SHARE;
        IF NOT FOUND THEN RAISE EXCEPTION 'invalid scheduled conversation'; END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER scheduled_runs_conversation BEFORE INSERT OR UPDATE OF conversation ON scheduled_runs
FOR EACH ROW EXECUTE FUNCTION scheduled_runs_conversation_owner();
