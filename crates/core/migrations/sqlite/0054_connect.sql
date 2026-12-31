-- A session is the device identity. Logout/reset must also invalidate pending approvals.
CREATE UNIQUE INDEX sessions_owner_id ON sessions(owner_id, id);
CREATE TABLE connect_devices (
    owner_id TEXT NOT NULL,
    session_id TEXT PRIMARY KEY NOT NULL,
    fingerprint TEXT NOT NULL CHECK (length(fingerprint) = 43),
    push BIGINT NOT NULL CHECK (push IN (0, 1)),
    remote BIGINT NOT NULL CHECK (remote IN (0, 1)),
    UNIQUE (owner_id, fingerprint),
    FOREIGN KEY (owner_id, session_id) REFERENCES sessions(owner_id, id) ON DELETE CASCADE
);

CREATE TABLE connect_invites (
    id TEXT PRIMARY KEY NOT NULL,
    owner_id TEXT NOT NULL,
    approver_id TEXT NOT NULL,
    secret_hash TEXT NOT NULL,
    expires_at BIGINT NOT NULL,
    push BIGINT NOT NULL CHECK (push IN (0, 1)),
    remote BIGINT NOT NULL CHECK (remote IN (0, 1)),
    name TEXT,
    fingerprint TEXT CHECK (length(fingerprint) = 43),
    approved BIGINT NOT NULL DEFAULT 0 CHECK (approved IN (0, 1)),
    CHECK ((fingerprint IS NULL AND name IS NULL AND approved = 0)
        OR (fingerprint IS NOT NULL AND name IS NOT NULL)),
    FOREIGN KEY (owner_id, approver_id) REFERENCES sessions(owner_id, id) ON DELETE CASCADE
);
CREATE INDEX connect_invites_approver ON connect_invites(owner_id, approver_id);
CREATE INDEX connect_invites_expiry ON connect_invites(expires_at);
