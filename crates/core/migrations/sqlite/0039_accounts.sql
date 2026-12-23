CREATE TABLE accounts (
    id TEXT PRIMARY KEY NOT NULL,
    email TEXT NOT NULL UNIQUE CHECK (email = lower(email)),
    password_hash TEXT,
    display_name TEXT NOT NULL,
    role TEXT NOT NULL CHECK (role IN ('admin', 'user')),
    status TEXT NOT NULL CHECK (status IN ('active', 'disabled')),
    is_primary INTEGER NOT NULL DEFAULT 0 CHECK (is_primary IN (0, 1))
);
CREATE UNIQUE INDEX accounts_primary ON accounts(is_primary) WHERE is_primary = 1;

CREATE TABLE account_audit (
    id TEXT PRIMARY KEY NOT NULL,
    occurred_at BIGINT NOT NULL,
    actor_id TEXT NOT NULL REFERENCES accounts(id),
    target_id TEXT NOT NULL REFERENCES accounts(id),
    action TEXT NOT NULL
);

CREATE TABLE password_reset (
    owner_id TEXT PRIMARY KEY NOT NULL REFERENCES accounts(id),
    code_hash TEXT NOT NULL,
    expires_at BIGINT NOT NULL
);

-- Legacy password hashes were JSON strings. A first setup without a
-- local password (including OIDC-only) leaves the hash NULL.
INSERT INTO accounts(id, email, display_name, role, status, is_primary, password_hash)
VALUES ('00000000-0000-4000-8000-000000000001', 'admin@localhost.invalid', 'Admin',
        'admin', 'active', 1,
        (SELECT json_extract(value, '$') FROM settings WHERE key = 'admin_password_hash'));

ALTER TABLE settings RENAME TO legacy_settings;
CREATE TABLE settings (
    owner_id TEXT NOT NULL REFERENCES accounts(id),
    key TEXT NOT NULL,
    value TEXT NOT NULL,
    PRIMARY KEY (owner_id, key)
);
INSERT INTO settings(owner_id, key, value)
SELECT '00000000-0000-4000-8000-000000000001', key, value
FROM legacy_settings WHERE key <> 'admin_password_hash';
DROP TABLE legacy_settings;

ALTER TABLE sessions RENAME TO legacy_sessions;
CREATE TABLE sessions (
    id TEXT PRIMARY KEY NOT NULL,
    owner_id TEXT NOT NULL REFERENCES accounts(id),
    name TEXT NOT NULL,
    token_hash TEXT NOT NULL UNIQUE,
    created_at BIGINT NOT NULL,
    last_seen BIGINT NOT NULL,
    identity_hash TEXT
);
INSERT INTO sessions(id, owner_id, name, token_hash, created_at, last_seen, identity_hash)
SELECT id, '00000000-0000-4000-8000-000000000001', name, token_hash, created_at, last_seen, identity_hash
FROM legacy_sessions;
DROP TABLE legacy_sessions;
CREATE INDEX sessions_owner ON sessions(owner_id, created_at);
