-- Plan of an account, shown next to its name in the apps ("Name · Ultra"). There is a single
-- tier for now: every account, existing and new, is on Ultra.
ALTER TABLE accounts ADD COLUMN plan text NOT NULL DEFAULT 'Ultra';
