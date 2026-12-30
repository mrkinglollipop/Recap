-- MCP2a. 005 belongs to MCP1. OAuth clients and pending browser requests are not account-owned;
-- an existing Apple identity attaches an account only after verification. All secrets are SHA-256 hashes.
CREATE TABLE oauth_client (
    id TEXT PRIMARY KEY NOT NULL,
    redirect_uris TEXT NOT NULL CHECK (json_valid(redirect_uris)),
    name TEXT NOT NULL,
    grant_types TEXT NOT NULL CHECK (json_valid(grant_types)),
    auth_method TEXT NOT NULL CHECK (auth_method IN ('none', 'client_secret_post', 'client_secret_basic')),
    secret_hash TEXT,
    created_at INTEGER NOT NULL
) STRICT;

CREATE TABLE oauth_request (
    request_hash TEXT PRIMARY KEY NOT NULL,
    browser_hash TEXT NOT NULL,
    nonce_hash TEXT NOT NULL,
    client_id TEXT NOT NULL REFERENCES oauth_client(id) ON DELETE CASCADE,
    redirect_uri TEXT NOT NULL,
    state TEXT,
    challenge TEXT NOT NULL,
    resource TEXT NOT NULL,
    scope TEXT NOT NULL,
    account_id TEXT REFERENCES account(id) ON DELETE CASCADE,
    expires_at INTEGER NOT NULL
) STRICT;
CREATE INDEX oauth_request_expiry ON oauth_request(expires_at);

CREATE TABLE oauth_connection (
    id TEXT PRIMARY KEY NOT NULL,
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    client_id TEXT NOT NULL REFERENCES oauth_client(id) ON DELETE CASCADE,
    scope TEXT NOT NULL,
    resource TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    last_used_at INTEGER NOT NULL,
    revoked_at INTEGER
) STRICT;
CREATE INDEX oauth_connection_account ON oauth_connection(account_id);

CREATE TABLE oauth_code (
    code_hash TEXT PRIMARY KEY NOT NULL,
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    connection_id TEXT NOT NULL REFERENCES oauth_connection(id) ON DELETE CASCADE,
    redirect_uri TEXT NOT NULL,
    challenge TEXT NOT NULL,
    expires_at INTEGER NOT NULL
) STRICT;

CREATE TABLE oauth_token (
    token_hash TEXT PRIMARY KEY NOT NULL,
    account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    connection_id TEXT NOT NULL REFERENCES oauth_connection(id) ON DELETE CASCADE,
    kind TEXT NOT NULL CHECK (kind IN ('access', 'refresh')),
    expires_at INTEGER NOT NULL,
    consumed_at INTEGER
) STRICT;
CREATE INDEX oauth_token_connection ON oauth_token(connection_id);
