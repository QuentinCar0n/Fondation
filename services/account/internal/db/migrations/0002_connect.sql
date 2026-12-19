-- Fondation Connect: CLI link codes, webhook requests held for offline machines, push tokens.

-- `fondationd connect link`: a machine without an account shows a code; an approved device
-- types it, checks the keys behind it and signs the machine certificate.
CREATE TABLE host_links (
    code             text PRIMARY KEY,
    host_id          text NOT NULL UNIQUE,
    name             text NOT NULL,
    os               text NOT NULL DEFAULT '',
    arch             text NOT NULL DEFAULT '',
    version          text NOT NULL DEFAULT '',
    noise_pub        bytea NOT NULL,
    sign_pub         bytea NOT NULL,
    host_token_hash  bytea NOT NULL UNIQUE,
    requested_ip     text NOT NULL DEFAULT '',
    created_at       timestamptz NOT NULL DEFAULT now(),
    expires_at       timestamptz NOT NULL
);
CREATE INDEX host_links_expiry ON host_links(expires_at);

-- Webhook requests for a machine, sealed to its Noise key: the service cannot read them.
-- Deleted on acknowledgement, on expiry (24 h) or when the machine is removed.
CREATE TABLE webhook_queue (
    id          bigserial PRIMARY KEY,
    host_id     text NOT NULL REFERENCES hosts(id) ON DELETE CASCADE,
    sealed      bytea NOT NULL,
    size        int NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now(),
    expires_at  timestamptz NOT NULL
);
CREATE INDEX webhook_queue_host ON webhook_queue(host_id, id);
CREATE INDEX webhook_queue_expiry ON webhook_queue(expires_at);

-- APNs device token of an app install (activity push, off until an APNs key is configured).
ALTER TABLE devices ADD COLUMN push_token text;
ALTER TABLE devices ADD COLUMN push_sandbox boolean NOT NULL DEFAULT false;
