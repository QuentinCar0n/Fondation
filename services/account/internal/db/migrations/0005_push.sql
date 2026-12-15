-- Push to mobile (0.1.6): token rotation bookkeeping and Live Activity push tokens.
-- Additive only: existing rows keep working, nothing is rewritten.

-- When the app last sent its APNs token (a rotated token replaces the old one in place).
ALTER TABLE devices ADD COLUMN IF NOT EXISTS push_updated_at timestamptz;
-- A token moves with a reinstall or a new sign-in: lookups by token clear the old owner.
CREATE INDEX IF NOT EXISTS devices_push_token ON devices(push_token) WHERE push_token IS NOT NULL;

-- Push token of one Live Activity (ActivityKit `pushType: .token`), one per device and thread.
-- The system ends an activity after at most 12 h, so a token expires on its own.
CREATE TABLE IF NOT EXISTS live_activity_tokens (
    device_id  text NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
    thread_id  text NOT NULL,
    token      text NOT NULL,
    sandbox    boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    PRIMARY KEY (device_id, thread_id)
);
CREATE INDEX IF NOT EXISTS live_activity_tokens_expiry ON live_activity_tokens(expires_at);
