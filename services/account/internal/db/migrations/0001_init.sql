-- Fondation account service: initial schema.
-- No thread, message, file or prompt content is ever stored here.

CREATE EXTENSION IF NOT EXISTS citext;

CREATE TABLE accounts (
    id            uuid PRIMARY KEY,
    display_name  text NOT NULL DEFAULT '',
    email         citext,
    root_device_id text,
    created_at    timestamptz NOT NULL DEFAULT now(),
    deleted_at    timestamptz
);

-- One row per sign-in method linked to an account.
CREATE TABLE identities (
    id           uuid PRIMARY KEY,
    account_id   uuid NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    provider     text NOT NULL CHECK (provider IN ('apple', 'github', 'email', 'passkey')),
    subject      text NOT NULL,
    email        citext,
    label        text NOT NULL DEFAULT '',
    created_at   timestamptz NOT NULL DEFAULT now(),
    last_used_at timestamptz,
    UNIQUE (provider, subject)
);
CREATE INDEX identities_account ON identities(account_id);

CREATE TABLE passkey_credentials (
    id             uuid PRIMARY KEY,
    account_id     uuid NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    credential_id  bytea NOT NULL UNIQUE,
    credential     jsonb NOT NULL,
    name           text NOT NULL DEFAULT '',
    created_at     timestamptz NOT NULL DEFAULT now(),
    last_used_at   timestamptz
);
CREATE INDEX passkey_account ON passkey_credentials(account_id);

-- Single-use, short-lived challenges: magic links, OAuth states, WebAuthn sessions,
-- GitHub login codes. Only a SHA-256 of each secret is stored.
CREATE TABLE auth_challenges (
    id          uuid PRIMARY KEY,
    kind        text NOT NULL CHECK (kind IN ('magic_link', 'magic_code', 'oauth_state', 'webauthn', 'login_code')),
    secret_hash bytea NOT NULL UNIQUE,
    email       citext,
    account_id  uuid REFERENCES accounts(id) ON DELETE CASCADE,
    data        jsonb NOT NULL DEFAULT '{}'::jsonb,
    attempts    int NOT NULL DEFAULT 0,
    expires_at  timestamptz NOT NULL,
    used_at     timestamptz,
    created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX auth_challenges_expiry ON auth_challenges(expires_at);

-- Devices hold two public keys: X25519 for Noise, Ed25519 for signatures.
-- The private keys never leave the device.
CREATE TABLE devices (
    id                 text PRIMARY KEY,
    account_id         uuid NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    name               text NOT NULL,
    platform           text NOT NULL DEFAULT '',
    noise_pub          bytea NOT NULL,
    sign_pub           bytea NOT NULL UNIQUE,
    status             text NOT NULL CHECK (status IN ('pending', 'approved', 'denied', 'revoked')),
    issuer_device_id   text,
    cert_sig           bytea,
    revocation_sig     bytea,
    revoked_by         text,
    created_at         timestamptz NOT NULL DEFAULT now(),
    approved_at        timestamptz,
    revoked_at         timestamptz,
    last_seen_at       timestamptz,
    last_seen_ip       text
);
CREATE INDEX devices_account ON devices(account_id);

CREATE TABLE sessions (
    id            uuid PRIMARY KEY,
    account_id    uuid NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    device_id     text REFERENCES devices(id) ON DELETE CASCADE,
    family_id     uuid NOT NULL,
    refresh_hash  bytea NOT NULL UNIQUE,
    expires_at    timestamptz NOT NULL,
    rotated_at    timestamptz,
    revoked_at    timestamptz,
    created_at    timestamptz NOT NULL DEFAULT now(),
    ip            text NOT NULL DEFAULT '',
    user_agent    text NOT NULL DEFAULT ''
);
CREATE INDEX sessions_family ON sessions(family_id);
CREATE INDEX sessions_device ON sessions(device_id);

-- Hosts are machines running fondationd. A host starts as a join request
-- (status pending, account set from the join token) until an approved device adds it.
CREATE TABLE hosts (
    id                 text PRIMARY KEY,
    account_id         uuid NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    name               text NOT NULL,
    os                 text NOT NULL DEFAULT '',
    arch               text NOT NULL DEFAULT '',
    version            text NOT NULL DEFAULT '',
    noise_pub          bytea NOT NULL,
    sign_pub           bytea NOT NULL UNIQUE,
    status             text NOT NULL CHECK (status IN ('pending', 'approved', 'rejected', 'revoked')),
    host_token_hash    bytea NOT NULL UNIQUE,
    issuer_device_id   text,
    cert_sig           bytea,
    requested_ip       text NOT NULL DEFAULT '',
    created_at         timestamptz NOT NULL DEFAULT now(),
    approved_at        timestamptz,
    revoked_at         timestamptz,
    last_seen_at       timestamptz
);
CREATE INDEX hosts_account ON hosts(account_id);

CREATE TABLE join_tokens (
    id           uuid PRIMARY KEY,
    account_id   uuid NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    device_id    text NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
    secret_hash  bytea NOT NULL UNIQUE,
    expires_at   timestamptz NOT NULL,
    used_at      timestamptz,
    created_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE audit_log (
    id            bigserial PRIMARY KEY,
    account_id    uuid,
    actor         text NOT NULL DEFAULT '',
    action        text NOT NULL,
    target        text NOT NULL DEFAULT '',
    ip            text NOT NULL DEFAULT '',
    meta          jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX audit_account ON audit_log(account_id, created_at DESC);
