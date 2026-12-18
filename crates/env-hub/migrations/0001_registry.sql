CREATE TABLE environments (
    name TEXT PRIMARY KEY NOT NULL,
    record TEXT NOT NULL
);

-- Kept independently of environments: deleting the last registration must
-- not replay an old envs.json on the next boot.
CREATE TABLE registry_imports (source TEXT PRIMARY KEY NOT NULL);
