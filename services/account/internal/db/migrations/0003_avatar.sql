-- Profile image of an account. The service keeps only its own re-encoded JPEG renditions
-- (never the uploaded bytes): 512, 128 and 64 pixels square. The etag names the current
-- image; the apps cache by it and fetch again only when the profile shows a new one.
CREATE TABLE account_avatars (
    account_id  uuid PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
    etag        text NOT NULL,
    image_512   bytea NOT NULL,
    image_128   bytea NOT NULL,
    image_64    bytea NOT NULL,
    updated_at  timestamptz NOT NULL DEFAULT now()
);
