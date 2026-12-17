-- Remote MCP servers (Streamable HTTP).
CREATE TABLE mcp_servers (
    id           TEXT PRIMARY KEY,
    -- Tool prefix: mcp__<name>__<tool>. Lowercase letters, digits and '_'.
    name         TEXT NOT NULL UNIQUE,
    title        TEXT NOT NULL,
    url          TEXT NOT NULL,
    -- 'none', 'token' (static header from the vault) or 'oauth'.
    auth         TEXT NOT NULL,
    -- Vault secret holding the token or OAuth tokens.
    secret_id    TEXT,
    -- For 'token': header name and template, e.g. Authorization / Bearer {token}.
    auth_header  TEXT,
    auth_scheme  TEXT,
    enabled      INTEGER NOT NULL,
    -- 'user' or 'agent'.
    source       TEXT NOT NULL,
    -- Last tools/list result (JSON) and when it was taken.
    tools        TEXT,
    tools_at     BIGINT,
    -- 'modern' or 'legacy' once detected.
    era          TEXT,
    last_error   TEXT,
    created_at   BIGINT NOT NULL,
    updated_at   BIGINT NOT NULL
);
