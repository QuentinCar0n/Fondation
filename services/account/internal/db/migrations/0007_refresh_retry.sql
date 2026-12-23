-- A phone suspended before it reads the answer of a refresh keeps the old token (0.1.9).
-- parent_id: the session this one replaced. used_at: first request served with its access
-- token. superseded_at: its answer never arrived and the old token got another session.
-- Rows from before stay NULL: for them, reusing a rotated token still revokes the family.
ALTER TABLE sessions
    ADD COLUMN parent_id     uuid,
    ADD COLUMN used_at       timestamptz,
    ADD COLUMN superseded_at timestamptz;
