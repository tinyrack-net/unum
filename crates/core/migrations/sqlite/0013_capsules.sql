CREATE TABLE capsules (
    name TEXT PRIMARY KEY,
    revision BIGINT NOT NULL DEFAULT 1,
    generation TEXT NOT NULL,
    storage TEXT NOT NULL DEFAULT '{}'
);
CREATE TABLE capsule_files (
    capsule TEXT NOT NULL REFERENCES capsules(name) ON DELETE CASCADE,
    path TEXT NOT NULL,
    content TEXT NOT NULL,
    PRIMARY KEY (capsule, path)
);
-- Keep a tombstone even after uninstall, so a restart cannot resurrect old objects.
CREATE TABLE capsule_imports (name TEXT PRIMARY KEY);
