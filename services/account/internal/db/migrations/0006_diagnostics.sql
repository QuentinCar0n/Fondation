-- Crash and hang reports (0.1.8): what the apps send when "Share crash reports" is on.
-- Anonymous by design: no account, device or IP column. The body is the report the app
-- already redacted. Rows older than 30 days are purged by the service every hour.
CREATE TABLE IF NOT EXISTS diagnostic_reports (
    id          bigserial PRIMARY KEY,
    received_at timestamptz NOT NULL DEFAULT now(),
    platform    text NOT NULL,
    app_version text NOT NULL,
    os_version  text NOT NULL,
    body        jsonb NOT NULL
);
CREATE INDEX IF NOT EXISTS diagnostic_reports_received ON diagnostic_reports(received_at);
-- The app's report id (a hash of the report, or the .ips incident id): a batch resent after
-- a lost answer stores nothing twice.
CREATE UNIQUE INDEX IF NOT EXISTS diagnostic_reports_report_id ON diagnostic_reports((body->>'id'));
