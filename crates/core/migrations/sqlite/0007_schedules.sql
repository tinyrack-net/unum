ALTER TABLE conversations ADD COLUMN scheduled BIGINT NOT NULL DEFAULT 0;
CREATE TABLE scheduled_tasks (
 id TEXT PRIMARY KEY, definition TEXT NOT NULL, state TEXT NOT NULL,
 revision BIGINT NOT NULL, next_at BIGINT NOT NULL, occurrences BIGINT NOT NULL DEFAULT 0,
 failures BIGINT NOT NULL DEFAULT 0, created_at BIGINT NOT NULL, updated_at BIGINT NOT NULL
);
CREATE INDEX scheduled_due ON scheduled_tasks(state, next_at);
CREATE TABLE scheduled_runs (
 sequence INTEGER PRIMARY KEY AUTOINCREMENT,
 id TEXT UNIQUE NOT NULL, task_id TEXT NOT NULL REFERENCES scheduled_tasks(id) ON DELETE CASCADE,
 revision BIGINT NOT NULL, definition TEXT NOT NULL, scheduled_at BIGINT NOT NULL,
 slot BIGINT, started_at BIGINT, finished_at BIGINT, state TEXT NOT NULL,
 conversation TEXT, result TEXT NOT NULL DEFAULT '', unread BIGINT NOT NULL DEFAULT 0,
 UNIQUE(task_id, slot)
);
CREATE INDEX scheduled_history ON scheduled_runs(task_id, sequence);
CREATE INDEX scheduled_unread ON scheduled_runs(unread) WHERE unread=1;
CREATE UNIQUE INDEX scheduled_busy ON scheduled_runs(task_id) WHERE state IN ('queued','running');
CREATE TABLE scheduler_settings (id BIGINT PRIMARY KEY, enabled BIGINT NOT NULL, access_mode TEXT NOT NULL);
INSERT INTO scheduler_settings VALUES (1,1,'read_write');
