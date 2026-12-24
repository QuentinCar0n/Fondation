-- Machines that wait with `fondationd connect link` are found by their 13-character code too.
-- code_key: first 64 bits of the hash behind that code (certs.CodeKey). Postgres computes it
-- from the keys, so it is right for rows already there and for rows a version that does not
-- know the column inserts.
ALTER TABLE host_links ADD COLUMN code_key bytea
    GENERATED ALWAYS AS (substring(sha256('fondation-code/2'::bytea || sign_pub || noise_pub) from 1 for 8)) STORED;
CREATE INDEX host_links_code_key ON host_links(code_key);
