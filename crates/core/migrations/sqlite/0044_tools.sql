-- Preserve existing IDs (including Vault references) while moving uniqueness
-- of names and provider keys into the account namespace.
CREATE TABLE owned_mcp_servers (
    owner_id TEXT NOT NULL REFERENCES accounts(id),
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    title TEXT NOT NULL,
    url TEXT NOT NULL,
    auth TEXT NOT NULL,
    secret_id TEXT,
    auth_header TEXT,
    auth_scheme TEXT,
    enabled INTEGER NOT NULL,
    source TEXT NOT NULL,
    tools TEXT,
    tools_at BIGINT,
    era TEXT,
    last_error TEXT,
    created_at BIGINT NOT NULL,
    updated_at BIGINT NOT NULL,
    UNIQUE (owner_id, name)
);
INSERT INTO owned_mcp_servers
SELECT '00000000-0000-4000-8000-000000000001', id, name, title, url, auth, secret_id,
       auth_header, auth_scheme, enabled, source, tools, tools_at, era, last_error, created_at, updated_at
FROM mcp_servers;
DROP TABLE mcp_servers;
ALTER TABLE owned_mcp_servers RENAME TO mcp_servers;

CREATE TABLE owned_skills (
    owner_id TEXT NOT NULL REFERENCES accounts(id),
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    description TEXT NOT NULL,
    body TEXT NOT NULL,
    enabled INTEGER NOT NULL,
    source TEXT NOT NULL,
    created_at BIGINT NOT NULL,
    updated_at BIGINT NOT NULL,
    revision TEXT NOT NULL DEFAULT '',
    metadata TEXT NOT NULL DEFAULT '',
    UNIQUE (owner_id, name),
    UNIQUE (owner_id, id)
);
INSERT INTO owned_skills
SELECT '00000000-0000-4000-8000-000000000001', id, name, description, body, enabled,
       source, created_at, updated_at, revision, metadata FROM skills;
CREATE TABLE owned_skill_files (
    owner_id TEXT NOT NULL,
    skill_id TEXT NOT NULL,
    path TEXT NOT NULL,
    content TEXT NOT NULL,
    PRIMARY KEY (owner_id, skill_id, path),
    FOREIGN KEY (owner_id, skill_id) REFERENCES owned_skills(owner_id, id) ON DELETE CASCADE
);
INSERT INTO owned_skill_files
SELECT '00000000-0000-4000-8000-000000000001', skill_id, path, content FROM skill_files;
DROP TABLE skill_files;
DROP TABLE skills;
ALTER TABLE owned_skills RENAME TO skills;
ALTER TABLE owned_skill_files RENAME TO skill_files;

CREATE TABLE owned_model_catalog (
    owner_id TEXT NOT NULL REFERENCES accounts(id),
    key TEXT NOT NULL,
    window_size BIGINT,
    vision BIGINT,
    updated_at BIGINT NOT NULL,
    output_limit BIGINT CHECK (output_limit > 0),
    efforts TEXT,
    PRIMARY KEY (owner_id, key)
);
INSERT INTO owned_model_catalog
SELECT '00000000-0000-4000-8000-000000000001', key, window_size, vision, updated_at,
       output_limit, efforts FROM model_catalog;
DROP TABLE model_catalog;
ALTER TABLE owned_model_catalog RENAME TO model_catalog;

CREATE TABLE owned_notes (
    owner_id TEXT NOT NULL REFERENCES accounts(id),
    id TEXT PRIMARY KEY NOT NULL,
    project_id TEXT,
    title TEXT NOT NULL,
    content TEXT NOT NULL,
    revision BIGINT NOT NULL,
    created_at BIGINT NOT NULL,
    updated_at BIGINT NOT NULL,
    FOREIGN KEY (owner_id, project_id) REFERENCES projects(owner_id, id) ON DELETE CASCADE
);
INSERT INTO owned_notes
SELECT '00000000-0000-4000-8000-000000000001', id, project_id, title, content,
       revision, created_at, updated_at FROM notes;
DROP TABLE notes;
ALTER TABLE owned_notes RENAME TO notes;
CREATE INDEX notes_recent ON notes(owner_id, project_id, updated_at, id);
