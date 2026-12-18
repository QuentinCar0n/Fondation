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
  `FONDATION_DIAGNOSTICS_UPLOAD_URL` (both `InfoExtra.plist` files). Unset or empty: the switch
  is disabled and says "Not available in this build".
- Development override: environment variable `FONDATION_DIAGNOSTICS_UPLOAD_URL`.
- Only `https://` URLs are accepted, or `http://` on loopback for a local test server.

The upload is `POST <url>` with `Content-Type: application/json`, on an ephemeral session (no
cookie, no daemon credential), in batches of 25, a few seconds after launch and after each
MetricKit delivery. Sent ids are kept in `Diagnostics/uploaded.json` so a report goes out once.
A failure is logged under the `diagnostics` category and retried at the next launch.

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
no device id, account id or IP-derived field in the body; the receiving server must not log
client IPs against reports if the privacy policy promises anonymity.

The uploader is a protocol (`DiagnosticsUploader`): `HTTPDiagnosticsUploader` is the default,
tests and a future account-service endpoint plug in their own.

### Decision left to the owner

The Fondation account service (`services/account`) has no diagnostics endpoint today, so no URL
is configured and sharing is off in every build. To turn it on, pick one:

1. Add `POST /v1/diagnostics/reports` to the account service (unauthenticated, rate limited per
   IP, body capped at 1 MB, stored for 90 days), then set `FONDATION_DIAGNOSTICS_UPLOAD_URL` to
   it in the release configuration.
2. Point the build setting at another collector you operate that accepts the payload above.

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
