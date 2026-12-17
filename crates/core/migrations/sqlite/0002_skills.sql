-- Skills: a SKILL.md (front matter with name and description, then
-- instructions) plus attached files. The agent sees name and description
-- always and loads the rest on demand.
CREATE TABLE skills (
    id           TEXT PRIMARY KEY,
    name         TEXT NOT NULL UNIQUE,
    description  TEXT NOT NULL,
    body         TEXT NOT NULL,
    -- 0 or 1; the sqlx Any driver has no portable boolean.
    enabled      INTEGER NOT NULL,
    -- 'user' (made in Settings or imported) or 'agent' (written by the agent).
    source       TEXT NOT NULL,
    created_at   BIGINT NOT NULL,
    updated_at   BIGINT NOT NULL
);

CREATE TABLE skill_files (
    skill_id  TEXT NOT NULL REFERENCES skills (id) ON DELETE CASCADE,
    path      TEXT NOT NULL,
    content   TEXT NOT NULL,
    PRIMARY KEY (skill_id, path)
);
