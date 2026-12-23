-- One immutable issuer/subject binding per account, including the first administrator.
CREATE TABLE oidc_identities (
    identity_hash TEXT PRIMARY KEY NOT NULL,
    issuer TEXT NOT NULL,
    owner_id TEXT NOT NULL UNIQUE REFERENCES accounts(id) ON DELETE CASCADE
);
