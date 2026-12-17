-- Projects: a folder in an environment. Conversations of a project work
-- in that folder; the rest are global.
CREATE TABLE projects (
    id          TEXT PRIMARY KEY,
    name        TEXT NOT NULL,
    env         TEXT NOT NULL,
    path        TEXT NOT NULL,
    created_at  BIGINT NOT NULL,
    updated_at  BIGINT NOT NULL,
    UNIQUE (env, path)
);
ALTER TABLE conversations ADD COLUMN project_id TEXT;
CREATE INDEX conversations_project ON conversations (project_id);
