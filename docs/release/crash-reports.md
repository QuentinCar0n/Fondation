# Crash reports, diagnostics export and daemon logs

Audit 2026-12-18, items OPS2 (client observability), REL3 (swallowed errors) and OPS4 (log
rotation). This page says what is collected, where it is kept, what can leave the device, and
what a release must configure.

## What is collected

| Source | What | Where it is kept | Bound |
| --- | --- | --- | --- |
| MetricKit (Mac, iOS) | `MXCrashDiagnostic` | `Application Support/<bundle id>/Diagnostics/crashes/*.json` | 50 records |
| MetricKit (Mac, iOS) | `MXHangDiagnostic`, `MXCPUExceptionDiagnostic`, `MXDiskWriteExceptionDiagnostic`, daily `MXMetricPayload` | `Application Support/<bundle id>/Diagnostics/events/*.json` | 100 records, 64 KB each |
| macOS crash reports | the app's own `.ips` in `~/Library/Logs/DiagnosticReports` | read in place, never copied | 30 days, 20 reports |
| `FondationLog` (FondationHTTP) | failures on the network, sync, pairing, notifications, persistence and diagnostics paths | `os.Logger` (subsystem `com.ultra.fondation`) and an in-memory ring | 300 entries |
| Daemon panic hook | location, thread, redacted panic text, version | `<data_dir>/diagnostics/panics/*.json` | 20 records |
| Daemon stdout/stderr | `fondationd.log`, `fondationd.err.log` | `<data_dir>` | 10 MiB, `.1` to `.3` kept |

Code: `apple/Packages/FondationKit/Sources/FondationKit/CrashDiagnostics.swift` (collector),
`DiagnosticEvents.swift`, `DiagnosticsRedaction.swift`, `DiagnosticsSharing.swift`,
`DiagnosticsExport.swift`, `Sources/FondationHTTP/FondationLog.swift`;
`crates/fondation-remote/src/panic_guard/store.rs`; `crates/fondationd/src/log_rotation.rs`.

## Redaction (applied before anything is stored or leaves the device)

- E-mail addresses become `<email>`.
- `/Users/<name>` and `/home/<name>` become `~`; iOS container and simulator ids become
  `<container>` / `<id>`; the user name elsewhere becomes `<user>`.
- Credentials: same rules as the daemon's trace file (`observability::scrub`): `Bearer x`,
  `token=x`, `client_secret: x`, long opaque strings.
- MetricKit JSON loses `composedMessage` and `arguments` (an Objective-C exception's message can
  quote app data); the format string and the stack stay.
- Daemon panic text loses every double-quoted value; it is cut to 300 characters.
- `FondationLog` keeps only the operation name and the error domain and code. The error's own
  description goes to `os.Logger` as `.private`.

Nothing collected holds thread content, file contents or tokens.

## Share crash reports (opt-in, off by default)

Settings > Diagnostics (Mac: Crashes tab; iOS: "Help improve Fondation"). The switch is the
`UserDefaults` key `diagnostics.shareCrashReports`, false until the user turns it on.

Records are sent only when the switch is on **and** the build names an endpoint:

- Info.plist key `FondationDiagnosticsUploadURL`, filled from the build setting
  `FONDATION_DIAGNOSTICS_UPLOAD_URL` (both `InfoExtra.plist` files). Both apps set it in
  `project.yml` (`settings.base`, so Debug and Release) to the account service:
  `https://fondation-account.bluesky-d9367e29.westus3.azurecontainerapps.io/diagnostics`
  (`AccountStore.builtInServiceURL` + `/diagnostics`). Unset or empty: the switch is disabled
  and says "Not available in this build".
- Development override: environment variable `FONDATION_DIAGNOSTICS_UPLOAD_URL` (for example
  `http://127.0.0.1:58080/diagnostics` against the docker-compose service).
- Only `https://` URLs are accepted, or `http://` on loopback for a local test server.

The upload is `POST <url>` with `Content-Type: application/json`, on an ephemeral session (no
cookie, no daemon credential), in batches of 25, a few seconds after launch and after each
MetricKit delivery. Sent ids are kept in `Diagnostics/uploaded.json` so a report goes out once.
A network failure or any other status (404, 429, 5xx) is logged under the `diagnostics`
category and retried at the next launch. A 400, 413, 415 or 422 means the server will refuse
that batch again: it is logged (`crash_reports.rejected`) and marked sent, so it never blocks
the later batches.

Payload (schema 1):

```json
{
  "schema": 1,
  "platform": "mac",
  "osVersion": "26.1.0",
  "appVersion": "0.1.0",
  "build": "10099",
  "reports": [
    {
      "id": "9f2c...",
      "kind": "crash",
      "timestamp": "2026-12-18T09:12:00Z",
      "appVersion": "0.1.0",
      "build": "10099",
      "summary": "SIGABRT, Namespace SIGNAL, Code 0x6",
      "frames": ["libsystem_kernel.dylib +0x9650", "FondationMac +0xff"],
      "detail": "<sanitized MetricKit JSON or redacted .ips text>"
    }
  ]
}
```

`kind` is one of `crash`, `hang`, `cpuException`, `diskWriteException`, `dailyMetrics`. There is
no device id, account id or IP-derived field in the body. Before sending, the app bounds each
report (`DiagnosticsUploadPayload.Report`): `detail` cut to 64 KiB, `summary` to 1 KiB, at most
32 frames of 256 bytes each (a cut text ends with `...[cut]`).

The uploader is a protocol (`DiagnosticsUploader`): `HTTPDiagnosticsUploader` is the default,
tests plug in their own.

### Server: `POST /diagnostics` on the account service

Code: `services/account/internal/app/diagnostics.go`, migration
`internal/db/migrations/0006_diagnostics.sql`. Public route (no account, no token).

| Check | Answer |
| --- | --- |
| More than 20 requests per hour from one client IP (in-memory token bucket, the IP is never stored) | 429 `rate_limited`, `Retry-After: 3600` |
| `Content-Type` other than `application/json` (parameters such as `charset` allowed) | 415 `content_type` |
| Body over 4 MiB | 413 `too_large` |
| Body that is not JSON of the shape above | 400 `bad_json` |
| `schema` not 1, `platform` not `mac`/`ios`, missing `osVersion` or `appVersion`, a report without `id`, known `kind` or `timestamp`, a control character in an id or version | 400 `invalid` |
| 0 or more than 25 reports | 400 `batch_size` |
| A report over its limits (`detail` 80 KiB, `summary` 2 KiB, 64 frames of 512 bytes, 96 KiB in all) | 413 `report_too_large` |
| Database failure | 500 `internal` |
| Accepted | 200 `{"received": n, "stored": m}` |

Errors use the service's usual body `{"error": {"code", "message"}}`. A rejected batch stores
nothing. Unknown JSON fields are ignored and never stored.

Stored in table `diagnostic_reports`, one row per report: `received_at`, `platform`,
`app_version`, `os_version` (from the batch) and `body` (jsonb: the report object above, rebuilt
from the known fields only). No account id, device id or IP address. A unique index on
`body->>'id'` keeps a resent report once (`stored` counts only new rows). Rows older than 30
days are deleted every hour by the service (`diagnosticsJanitor`).

Logs (zerolog, module `api`): `diagnostics_received` (info: report count, stored count,
platform, app version), `diagnostics_rejected` (debug: reason, status),
`diagnostics_store_failed` (error), `diagnostics_purged` (info: count),
`diagnostics_purge_failed` (warn). Report contents never reach a log. The shared access log
line keeps its usual `remote_ip` field: at debug (silent by default) for an accepted request,
at info for a refused one; no line holds both an IP and a report.

Metrics (`GET /metrics`): `fondation_account_diagnostics_reports_received_total`,
`fondation_account_diagnostics_reports_stored_total`,
`fondation_account_diagnostics_rejected_total{reason}` (the codes of the table above, plus
`store_failed`), `fondation_account_diagnostics_reports_purged_total`.

### Reading the reports

```sh
scripts/diagnostics/fetch-recent                 # last 7 days, 50 newest, one line each
scripts/diagnostics/fetch-recent --kind crash --days 30 --full
scripts/diagnostics/fetch-recent --json | jq .
```

The script reads `DIAGNOSTICS_DATABASE_URL`, or the Key Vault secret `database-url` with `az`.
It runs read only. The Azure Postgres firewall admits only Azure services; open it for your
address while you read, then close it:

```sh
IP=$(curl -s https://api.ipify.org)
az postgres flexible-server firewall-rule create -g fondation-account -n fondacct-pg-6sjx2f \
  -r read-diagnostics --start-ip-address "$IP" --end-ip-address "$IP"
scripts/diagnostics/fetch-recent
az postgres flexible-server firewall-rule delete -g fondation-account -n fondacct-pg-6sjx2f \
  -r read-diagnostics --yes
```

The same query by hand:

```sql
SELECT received_at, platform, app_version, os_version, body->>'kind' AS kind,
       body->>'summary' AS summary, body->'frames' AS frames
FROM diagnostic_reports
WHERE received_at > now() - interval '7 days'
ORDER BY received_at DESC
LIMIT 50;
```

### Deploying

1. Build and deploy the account service with this change (it is 0.1.8 or later): migration
   `0006_diagnostics.sql` runs by itself at start (`migrations_applied` in `service_starting`).
   No new environment variable or secret. See `services/account/infra/README.md`.
2. Check: `curl -s -o /dev/null -w '%{http_code}\n' -X POST -H 'Content-Type: application/json'
   -d '{}' <url>` answers 400 (the route exists and validates).
3. Ship app builds made from this `project.yml`: the switch is then available. Builds made
   before step 1 reaches production get 404 and retry at the next launch.

Before enabling it in a store build: update the privacy policy and the App Store privacy label
(Diagnostics > Crash Data, Performance Data; not linked to the user).

## Export diagnostics

Settings > Diagnostics > Export diagnostics (Mac: Crashes tab, with Share and Show in Finder;
iOS: share sheet). The zip `Fondation-diagnostics-<date>.zip` holds:

- `manifest.json`: app, build, OS, platform, sharing switch, counts;
- `crashes/`, `events/`: the redacted records;
- `client-log.json`: the `FondationLog` ring;
- `logs/daemon-diagnostics.json`: `GET /api/diagnostics/export` from the connected daemon (its
  panics and the last 128 KB of `fondationd.log` and `fondationd.err.log`, redacted server side
  and again client side). On the Mac, when the daemon does not answer, the local
  `fondationd.log` tail instead;
- `logs/relay-tunnel.log`: the account relay connection log tail, when present;
- `README.txt`.

The zip is built with `NSFileCoordinator` (`.forUploading`): no third-party zip code.

## Client logs (REL3)

`FondationLog` categories: `network`, `sync`, `pairing`, `notifications`, `persistence`,
`diagnostics`. Read them with:

```sh
log stream --predicate 'subsystem == "com.ultra.fondation"' --level debug
```

Paths that now log instead of failing silently:

- every daemon request through `DaemonClient` (`data`, `upload`, `bytes`, `download`) and the
  store's `daemonData`: transport failures, 401 after retry and 5xx, with the path's ids masked;
- the event WebSocket (`/ws-json`): receive failures, ping timeouts, failed resync sends;
- the account relay tunnel: listener rebinds, Noise decrypt and encrypt failures, the stored
  direct-link info;
- pairing: client-token read and write, pairing exchange answers, scopes, paired-client list and
  revoke;
- notifications: authorization request and delivery (`AppNoticeCenter`), push and Live Activity
  token registration (`AccountStore`), APNs registration failure and the stored registration
  (`MobilePush`);
- cache writes: thread page cache, activity list cache, forge list cache.

## Daemon log rotation (OPS4)

`fondationd up` rotates `fondationd.log` and `fondationd.err.log` in its data directory at start
and every 10 minutes: over 10 MiB the file moves to `.1` (`.1` to `.2`, `.2` to `.3`, the old
`.3` is dropped). When the daemon's own stdout or stderr writes the rotated file (launchd's
`StandardOutPath`, or the Mac app's child), a fresh file is opened and `dup2`ed onto that
descriptor, so no line is lost. The live files are narrowed to mode 0600. The Mac app keeps its
own launch-point rotation and 50 MiB hard cap (`DaemonLogRotation`) as a second guard.
