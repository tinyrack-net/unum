-- Empty database only. Keep the historical constraint names for owner scoping.
CREATE TABLE capsule_ids (id TEXT CONSTRAINT pod_ids_pkey PRIMARY KEY);
CREATE TABLE capsule_projects (
    id TEXT CONSTRAINT pods_pkey PRIMARY KEY,
    title TEXT NOT NULL, code TEXT NOT NULL, revision BIGINT NOT NULL DEFAULT 1 CHECK (revision > 0),
    browser BIGINT NOT NULL DEFAULT 0 CHECK (browser IN (0,1)),
    internet BIGINT NOT NULL DEFAULT 0 CHECK (internet IN (0,1)),
    personal_data BIGINT NOT NULL DEFAULT 0 CHECK (personal_data IN (0,1)),
    files TEXT NOT NULL DEFAULT '{}', has_view BIGINT NOT NULL DEFAULT 1 CHECK (has_view IN (0,1)),
    epoch TEXT NOT NULL DEFAULT '', description TEXT NOT NULL DEFAULT '',
    icon TEXT NOT NULL DEFAULT '', color TEXT NOT NULL DEFAULT ''
);
CREATE TABLE capsule_history (
    id TEXT NOT NULL CONSTRAINT pod_history_id_fkey REFERENCES capsule_projects(id) ON DELETE CASCADE,
    revision BIGINT NOT NULL, title TEXT NOT NULL, code TEXT NOT NULL, files TEXT NOT NULL,
    has_view BIGINT NOT NULL DEFAULT 1 CHECK (has_view IN (0,1)),
    description TEXT NOT NULL DEFAULT '', icon TEXT NOT NULL DEFAULT '', color TEXT NOT NULL DEFAULT '',
    CONSTRAINT pod_history_pkey PRIMARY KEY (id, revision)
);
