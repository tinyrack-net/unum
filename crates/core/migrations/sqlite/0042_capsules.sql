-- Preserve legacy IDs, history, permanent reservations and import tombstones
-- for the original account. A history row must reference the same owner.
CREATE TABLE capsule_projects_new (
    owner_id TEXT NOT NULL REFERENCES accounts(id),
    id TEXT NOT NULL,
    title TEXT NOT NULL,
    code TEXT NOT NULL,
    revision BIGINT NOT NULL DEFAULT 1 CHECK (revision > 0),
    generation BIGINT NOT NULL DEFAULT 0 CHECK (generation >= 0),
    capsule_names BIGINT NOT NULL DEFAULT 0 CHECK (capsule_names IN (0,1)),
    storage TEXT NOT NULL DEFAULT '{}',
    db_image TEXT NOT NULL DEFAULT '',
    files TEXT NOT NULL DEFAULT '{}',
    browser BIGINT NOT NULL DEFAULT 0 CHECK (browser IN (0,1) AND (browser = 0 OR capsule_names = 0)),
    feed_state TEXT NOT NULL DEFAULT '{}',
    internet BIGINT NOT NULL DEFAULT 0 CHECK (internet IN (0,1)),
    capsule_tool TEXT,
    capsule_digest TEXT CHECK (
        (capsule_tool IS NULL AND capsule_digest IS NULL) OR
        (capsule_tool IS NOT NULL AND capsule_digest IS NOT NULL AND browser=0 AND internet=0)
    ),
    personal_data BIGINT NOT NULL DEFAULT 0 CHECK (personal_data IN (0,1)),
    has_view BIGINT NOT NULL DEFAULT 1 CHECK (has_view IN (0,1)),
    epoch TEXT NOT NULL DEFAULT '',
    description TEXT NOT NULL DEFAULT '',
    icon TEXT NOT NULL DEFAULT '',
    color TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (owner_id, id)
);
CREATE TABLE capsule_history_new (
    owner_id TEXT NOT NULL,
    id TEXT NOT NULL,
    revision BIGINT NOT NULL,
    title TEXT NOT NULL,
    code TEXT NOT NULL,
    files TEXT NOT NULL,
    has_view BIGINT NOT NULL DEFAULT 1 CHECK (has_view IN (0,1)),
    description TEXT NOT NULL DEFAULT '',
    icon TEXT NOT NULL DEFAULT '',
    color TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (owner_id, id, revision),
    FOREIGN KEY (owner_id, id) REFERENCES capsule_projects_new(owner_id, id) ON DELETE CASCADE
);
CREATE TABLE capsule_ids_new (
    owner_id TEXT NOT NULL REFERENCES accounts(id),
    id TEXT NOT NULL,
    PRIMARY KEY (owner_id, id)
);
CREATE TABLE capsule_imports_new (
    owner_id TEXT NOT NULL REFERENCES accounts(id),
    name TEXT NOT NULL,
    PRIMARY KEY (owner_id, name)
);
INSERT INTO capsule_projects_new SELECT '00000000-0000-4000-8000-000000000001', p.* FROM capsule_projects p;
INSERT INTO capsule_history_new SELECT '00000000-0000-4000-8000-000000000001', h.* FROM capsule_history h;
INSERT INTO capsule_ids_new SELECT '00000000-0000-4000-8000-000000000001', id FROM capsule_ids;
INSERT INTO capsule_imports_new SELECT '00000000-0000-4000-8000-000000000001', name FROM capsule_imports;
DROP TABLE capsule_history;
DROP TABLE capsule_projects;
DROP TABLE capsule_ids;
DROP TABLE capsule_imports;
ALTER TABLE capsule_projects_new RENAME TO capsule_projects;
ALTER TABLE capsule_history_new RENAME TO capsule_history;
ALTER TABLE capsule_ids_new RENAME TO capsule_ids;
ALTER TABLE capsule_imports_new RENAME TO capsule_imports;
