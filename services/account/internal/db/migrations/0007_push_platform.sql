-- Push to Android: which service a device's push token belongs to ('apns' or 'fcm').
-- Additive only: existing tokens are APNs tokens.
ALTER TABLE devices ADD COLUMN IF NOT EXISTS push_platform text NOT NULL DEFAULT 'apns';
