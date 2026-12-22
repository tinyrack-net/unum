CREATE TABLE pods (
    id TEXT PRIMARY KEY NOT NULL,
    title TEXT NOT NULL,
    code TEXT NOT NULL,
    revision BIGINT NOT NULL DEFAULT 1 CHECK (revision > 0),
    generation BIGINT NOT NULL DEFAULT 0 CHECK (generation >= 0),
    capsule_names BIGINT NOT NULL DEFAULT 0 CHECK (capsule_names IN (0,1)),
    storage TEXT NOT NULL DEFAULT '{}'
);
