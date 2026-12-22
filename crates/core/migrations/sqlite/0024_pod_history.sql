-- Reserve IDs at creation, not deletion: even a concurrent create waiting
-- on a delete cannot reuse an ID observed by an old approval or view.
CREATE TABLE pod_ids (id TEXT PRIMARY KEY NOT NULL);
INSERT INTO pod_ids(id) SELECT id FROM pods;

CREATE TABLE pod_history (
    id TEXT NOT NULL REFERENCES pods(id) ON DELETE CASCADE,
    revision BIGINT NOT NULL,
    title TEXT NOT NULL,
    code TEXT NOT NULL,
    files TEXT NOT NULL,
    PRIMARY KEY (id, revision)
);
