ALTER TABLE scheduled_runs RENAME TO legacy_runs;
ALTER TABLE scheduled_tasks RENAME TO legacy_tasks;
CREATE TABLE scheduled_tasks (
 id TEXT PRIMARY KEY NOT NULL, definition TEXT NOT NULL, state TEXT NOT NULL,
 revision BIGINT NOT NULL, next_at BIGINT NOT NULL, occurrences BIGINT NOT NULL DEFAULT 0,
 failures BIGINT NOT NULL DEFAULT 0, created_at BIGINT NOT NULL, updated_at BIGINT NOT NULL,
 owner_id TEXT NOT NULL REFERENCES accounts(id),
 UNIQUE(owner_id,id)
);
CREATE TABLE scheduled_runs (
 sequence INTEGER PRIMARY KEY AUTOINCREMENT,
 id TEXT UNIQUE NOT NULL, task_id TEXT NOT NULL,
 revision BIGINT NOT NULL, definition TEXT NOT NULL, scheduled_at BIGINT NOT NULL,
 slot BIGINT, started_at BIGINT, finished_at BIGINT, state TEXT NOT NULL,
 conversation TEXT, result TEXT NOT NULL DEFAULT '', unread BIGINT NOT NULL DEFAULT 0,
 owner_id TEXT NOT NULL,
 FOREIGN KEY(owner_id,task_id) REFERENCES scheduled_tasks(owner_id,id) ON DELETE CASCADE,
 UNIQUE(task_id, slot)
);
INSERT INTO scheduled_tasks SELECT *, '00000000-0000-4000-8000-000000000001' FROM legacy_tasks;
INSERT INTO scheduled_runs SELECT *, '00000000-0000-4000-8000-000000000001' FROM legacy_runs;
DROP TABLE legacy_runs;
DROP TABLE legacy_tasks;
CREATE INDEX scheduled_due ON scheduled_tasks(state, next_at);
CREATE INDEX scheduled_history ON scheduled_runs(task_id, sequence);
CREATE UNIQUE INDEX scheduled_busy ON scheduled_runs(task_id) WHERE state IN ('queued','running');
CREATE INDEX scheduled_queue ON scheduled_runs(scheduled_at) WHERE state='queued';
CREATE INDEX scheduled_owner_unread ON scheduled_runs(owner_id) WHERE unread=1;

ALTER TABLE scheduler_settings RENAME TO legacy_scheduler_settings;
CREATE TABLE scheduler_settings (
 owner_id TEXT PRIMARY KEY NOT NULL REFERENCES accounts(id),
 enabled BIGINT NOT NULL, access_mode TEXT NOT NULL
);
INSERT INTO scheduler_settings SELECT '00000000-0000-4000-8000-000000000001', enabled, access_mode FROM legacy_scheduler_settings;
DROP TABLE legacy_scheduler_settings;

-- History survives deletion of its conversation. Check the link when written.
CREATE TRIGGER scheduled_tasks_fixed_owner BEFORE UPDATE OF owner_id ON scheduled_tasks
WHEN NEW.owner_id <> OLD.owner_id BEGIN SELECT RAISE(ABORT,'invalid owner change'); END;
CREATE TRIGGER scheduled_runs_fixed_owner BEFORE UPDATE OF owner_id ON scheduled_runs
WHEN NEW.owner_id <> OLD.owner_id BEGIN SELECT RAISE(ABORT,'invalid owner change'); END;
CREATE TRIGGER scheduled_runs_conversation_insert BEFORE INSERT ON scheduled_runs
WHEN NEW.conversation IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM conversations WHERE owner_id=NEW.owner_id AND id=NEW.conversation AND scheduled=1
) BEGIN SELECT RAISE(ABORT,'invalid scheduled conversation'); END;
CREATE TRIGGER scheduled_runs_conversation_update BEFORE UPDATE OF conversation ON scheduled_runs
WHEN NEW.conversation IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM conversations WHERE owner_id=NEW.owner_id AND id=NEW.conversation AND scheduled=1
) BEGIN SELECT RAISE(ABORT,'invalid scheduled conversation'); END;
