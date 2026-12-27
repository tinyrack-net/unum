-- Owner consent to unattended refreshes: the reviewed digest, empty when off.
ALTER TABLE capsule_projects ADD COLUMN refresh_digest TEXT NOT NULL DEFAULT '';
-- Only finished runs. A running refresh lives in memory and never survives a restart.
CREATE TABLE capsule_refreshes (
    owner_id TEXT NOT NULL,
    id TEXT NOT NULL,
    run TEXT NOT NULL,
    digest TEXT NOT NULL,
    state TEXT NOT NULL,
    started_at BIGINT NOT NULL,
    finished_at BIGINT NOT NULL,
    last_success_at BIGINT,
    message TEXT,
    login_url TEXT,
    PRIMARY KEY (owner_id, id),
    FOREIGN KEY (owner_id, id) REFERENCES capsule_projects(owner_id, id) ON DELETE CASCADE
);
