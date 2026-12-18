# Remote desktop: control the Mac from the Fondation apps

Date: 2026-12-16. Status: approved design, phase 1 in implementation.

## 1. Goal

From the Fondation iPhone and iPad apps, see the Mac screen live and drive it: pointer (trackpad
mode or direct touch), clicks, scroll, keyboard (software and hardware), text, clipboard. It works
everywhere: on the LAN, over Tailscale and through the Fondation Connect relay. Nothing else to
install: the Mac side lives in Fondation.app.

Success: on an iPad on Wi-Fi or on 5G through the relay, open "Mac", see the screen and drive it.

Out of scope for v1: extended display (virtual display), agents driving the desktop through MCP
(the bots already have the computer tools), remote unlock of a locked Mac, audio.

## 2. Phases

- **Phase 1 (this spec, implemented now).** Capture, encode and inject in the existing
  `FondationComputerHelper.app`; stream through `fondationd` over a WebSocket route. The relay
  already carries WebSockets, so phase 1 works everywhere.
- **Phase 2 (later spec section, separate plan).** Direct QUIC path with Jumpspace's transport
  (`jumpspace-net`, `-host-core`, `-client-core`, `-proto`, `-crypto`, `-region`, vendored at a
  pinned commit by `scripts/sync-jumpspace.sh`, shipped under Fondation's licence). The client
  tries QUIC for 1.5 s, falls back to the WebSocket, and retries direct every 30 s. The TLS
  identity is pinned through the Noise channel (fingerprint plus a 60 s one-time ticket), so no
  SPAKE2 PIN. Phase 2 needs the Jumpspace tree committed (it has uncommitted work today).

## 3. Architecture (phase 1)

```
iPhone / iPad (FondationKit DesktopStream)
    | WebSocket /api/desktop/stream   (LAN, Tailscale, or Connect relay tunnel)
fondationd (crates/fondation-remote/src/desktop.rs)
    | Unix socket <data>/desktop.sock (binary frames up, JSON lines down)
FondationComputerHelper.app (ComputerHelperCore/Desktop/*)
    ScreenCaptureKit -> VideoToolbox HEVC (H.264 fallback) ; CGEvent injection ; NSPasteboard
```

Design change from the first draft: no new `Fondation Desktop.app`. `FondationComputerHelper.app`
already is the signed helper embedded in `Contents/Helpers`, registered as a login item, holding
the Screen Recording and Accessibility grants, with a takeover banner and a token checked socket.
Remote desktop is a second socket of that helper. One helper, one set of permissions.

Jumpspace's encoder rules stay in use: `KeyframePolicy` (`vendor/jumpspace-policy`) coalesces
forced keyframes in the daemon. The helper's capture and encoder follow Jumpspace Host's choices
(low latency real time VideoToolbox session, no B-frames, keyframes on demand, HEVC when available).

### 3.1 Units

| Unit | Where | Does |
|---|---|---|
| `desktop.rs` | `crates/fondation-remote/src/` | Settings, routes, helper connection, viewers, consent, backpressure |
| Desktop module | `apple/Tools/FondationComputerHelper/Sources/ComputerHelperCore/Desktop/` | Socket server, capture, encoder, injector, clipboard, consent alert, session indicator |
| `DesktopStream`, `DesktopInput` | `apple/Packages/FondationKit/Sources/FondationKit/` | WebSocket client, HEVC/H.264 decode, input encoding, key code tables |
| `RemoteDesktopView` | FondationKit (shared) plus entry points in `FondationMobile` and `FondationMac` | The full screen view, trackpad gestures, toolbar; Settings section on the Mac |

## 4. Security

- **Master switch** `enabled`, off by default, in `<data>/desktop.json`. Off: the stream route
  answers `disabled` and closes; the helper is told to stop.
- **Ask on the Mac**, `ask_each_time`, on by default: every new viewer session shows an alert on
  the Mac ("<device> wants to control this Mac", Allow / Deny, 30 s, no answer = deny). Off means
  unattended control.
- **Who can connect:** only peers the daemon guard already lets in (local, API token, or the Noise
  authenticated Connect tunnel of an approved device). Settings changes (`PUT
  /api/desktop/settings`) are refused through the tunnel (403): enabling remote control is only
  done on the Mac itself.
- **Indicator:** while any session is live, the helper shows a menu bar item listing the
  connected devices with "Stop all". Stop ends every session at once.
- **Deferred:** a per-device `desktop:control` scope. The tunnel does not pass the device identity
  to HTTP handlers today; the client sends its device name for display only. Phase 2 adds the
  identity and the scope.
- **Logs:** session start and end (device name, duration, via). Never a frame, a key or clipboard
  text.

## 5. Protocols

### 5.1 Daemon to helper: `<data>/desktop.sock`

`<data>` is the Mac app daemon's data directory (`~/Library/Application Support/Fondation`), the
folder of `computer.sock` and `computer.token`. The helper listens (socket mode only, not stdio,
not guest); the daemon connects. Socket file mode 0600.

Daemon to helper: one JSON object per line. The first line must be
`{"type":"hello","version":1,"token":"<contents of computer.token>"}`; a wrong token closes the
connection. One daemon connection at a time (a new one replaces the old).

| Command | Fields |
|---|---|
| `hello` | `version`, `token` |
| `start` | `display` (u32 or null for main), `fps`, `bitrate` (bit/s), `scale` (0.25 to 1), `codec` (`hevc` or `h264`) |
| `rate` | `fps`, `bitrate`, `scale` |
| `keyframe` | (none) next frame is a keyframe |
| `stop` | (none) stop capture |
| `consent` | `session` (string), `device` (string), `timeout_ms` |
| `sessions` | `active`: array of `{session, device}`; empty hides the indicator |
| `pointer` | `phase` (`move`, `down`, `up`), `x`, `y` (0 to 1 of the captured display), `button` (`left`, `right`, `middle`), `clicks` (1 to 3, optional) |
| `pointer_delta` | `dx`, `dy` (points), `buttons` (array of held buttons, may be empty) |
| `scroll` | `dx`, `dy` (pixels), `phase` (`began`, `changed`, `ended`, `none`) |
| `key` | `code` (macOS virtual key code, 0 to 127), `down` (bool), `mods` (array of `cmd`, `opt`, `ctrl`, `shift`, `fn`) |
| `text` | `text` (typed as Unicode, for IME and emoji) |
| `gesture` | `kind` (`magnify`, `rotate`), `value`, `phase`; the helper may ignore it in v1 |
| `clipboard` | `text`: set the Mac clipboard |

Helper to daemon: binary frames `[u8 kind][u32 big endian length][payload]`.

| Kind | Payload |
|---|---|
| 1 format | u8 codec (1 H.264, 2 HEVC), u16 width, u16 height, u8 count, then count x (u16 length, parameter set). HEVC sends VPS, SPS, PPS; H.264 sends SPS, PPS |
| 2 frame | u8 flags (bit 0 keyframe), u64 capture time (microseconds), then the NAL units each prefixed by a 4 byte big endian length |
| 3 log | UTF-8 text |
| 5 clipboard | UTF-8 text: the Mac clipboard changed (polled, 500 ms) |
| 6 event | UTF-8 JSON, below |

Events (kind 6):

- `{"type":"hello","version":1,"permissions":{"screenRecording":b,"accessibility":b},"displays":[{"id":u32,"name":s,"width":n,"height":n,"main":b}]}` after a good `hello`, and again when displays or permissions change.
- `{"type":"consent","session":s,"granted":b}`
- `{"type":"state","capturing":b,"locked":b,"display":u32}`
- `{"type":"error","code":"permission_missing"|"capture_failed"|"encoder_failed","message":s}`
- `{"type":"stop_requested"}` the user chose Stop all on the Mac.

### 5.2 Client to daemon: `GET /api/desktop/stream` (WebSocket)

Query: `display`, `fps`, `bitrate`, `scale`, `codec`, `device` (display name of the client), all
optional. Defaults: 60 fps, 12 Mbit/s, scale 1 for local, token and LAN peers; 30 fps, 4 Mbit/s,
scale 0.6 through the Connect tunnel.

Server binary messages: `[u8 kind]` followed by the helper payload unchanged, for kinds 1
(format), 2 (frame) and 5 (clipboard). No length field (one WebSocket message per packet).

Server text messages:

- `{"type":"hello","displays":[...],"display":u32}`
- `{"type":"state","state":s,"message":s?}` with `state` one of `disabled`, `waiting_consent`,
  `live`, `denied`, `locked`, `permission_missing`, `unavailable`, `stopped`.
- `{"type":"pong","t":n}`

Client text messages: the input commands of 5.1 (`pointer`, `pointer_delta`, `scroll`, `key`,
`text`, `gesture`, `clipboard`), forwarded to the helper after validation (ranges clamped, unknown
types dropped), plus `{"type":"keyframe"}`, `{"type":"rate","fps","bitrate","scale"}`,
`{"type":"display","id":u32}`, `{"type":"ping","t":n}`. Input is ignored until the session is
`live`.

### 5.3 REST

- `GET /api/desktop/status`: `{"enabled","ask_each_time","helper":"connected"|"not_running"|"unavailable","permissions":{...}|null,"displays":[...],"sessions":[{"id","device","since_ms","via"}]}`. `via` is `local`, `token` or `tunnel`.
- `PUT /api/desktop/settings` `{"enabled"?: bool, "ask_each_time"?: bool}`: answers the new
  settings; 403 through the tunnel. Turning `enabled` off ends every session.
- `POST /api/desktop/stop`: ends every session.

## 6. Daemon behaviour

- **Helper connection.** Connected on the first viewer. If `desktop.sock` is missing, the daemon
  opens the helper (`open -g -b com.ultra.fondation.computer-helper`) and retries for 5 s, then
  answers `unavailable`. Kept for 30 s after the last viewer, then closed.
- **One capture, many viewers.** The helper runs one capture; the daemon asks for the maximum of
  the viewers' wanted fps, bitrate and scale. The last format is kept and sent first to a new
  viewer, followed by a keyframe request.
- **Consent.** With `ask_each_time`, a viewer is `waiting_consent` until the helper answers;
  denied or timed out sends `denied` and closes.
- **Backpressure.** Each viewer has a small queue (8 packets). A viewer that falls behind drops to
  the next keyframe and a keyframe is requested through `KeyframePolicy` (at most one forced
  keyframe per 150 ms). A frame older than 250 ms is never sent.
- **Stop.** `stop_requested`, `POST /api/desktop/stop` and turning `enabled` off send `stopped`
  to every viewer and close them; capture stops when no viewer is left.

## 7. Helper behaviour

- Starts the desktop socket in socket mode next to `computer.sock`.
- Capture: `SCStream` on the chosen display, cursor drawn into the video (`showsCursor`), pixel
  format NV12 (`420v`), queue depth 3, minimum frame interval from `fps`; scale applied through
  the stream configuration width and height.
- Encoder: `VTCompressionSession`, HEVC (`kCMVideoCodecType_HEVC`, falls back to H.264 when the
  session cannot be created), real time, `PrioritizeEncodingSpeedOverQuality`, no frame
  reordering, `AverageBitRate` plus a `DataRateLimits` cap, `MaxKeyFrameInterval` 10 s, forced
  keyframe on request. A new format packet is sent on every keyframe whose parameter sets changed.
- Injection: `CGEvent` mouse events at the display point (`x * width + origin`), relative moves
  from the current cursor position clamped to the display, drags while a button is held, scroll
  wheel events in pixel units with phases, keyboard events by virtual key code with flags, text
  through `CGEvent.keyboardSetUnicodeString`. Without Accessibility: `error permission_missing`.
- Clipboard: poll `NSPasteboard.general.changeCount` every 500 ms while a session is live; a text
  change sends kind 5. `clipboard` from the daemon sets the pasteboard (and records the change
  count so it is not echoed back).
- Consent: an `NSAlert` style floating panel (no app activation), Allow / Deny, auto deny at the
  timeout.
- Indicator: an `NSStatusItem` shown while `sessions` is not empty, with the device names and
  "Stop all".
- Locked screen (`LockState`): `state locked`, capture paused.

## 8. Client behaviour

- **Entry points.** iPhone and iPad, never inside a project or a thread (shown when the daemon
  answers `/api/desktop/status` with `enabled`): a display button in the top bar of the thread
  list opens the full screen view in one tap, and a "Connect to <Mac>" row heads the Computers
  screen with the helper and permission state. Mac: Settings section "Remote
  desktop" with the switch, ask on connect, permission status (with buttons that open System
  Settings), the active sessions and Stop all.
- **View.** Full screen, aspect fit, `AVSampleBufferDisplayLayer`. Pinch zooms and pans the view
  locally (no event sent).
- **Trackpad mode (default).** One finger drag moves the pointer (`pointer_delta`, with
  acceleration), tap clicks, double tap double clicks, tap and drag drags, two finger tap right
  clicks, two finger drag scrolls. **Direct mode.** The finger is the pointer (`pointer` with
  absolute coordinates).
- **Toolbar.** Keyboard (software keyboard plus a row with Esc, Tab, Cmd, Opt, Ctrl, Shift as
  sticky modifiers and arrows), display picker, paste the phone clipboard to the Mac, mode switch,
  quality (measured fps), Stop.
- **Hardware keyboard.** `pressesBegan` and `pressesEnded` map `UIKeyboardHIDUsage` to macOS
  virtual key codes (`DesktopKeyMap`) with the modifier flags. Pointer from an iPad trackpad or
  mouse uses hover and indirect pointer events.
- **Clipboard.** Mac clipboard text arriving (kind 5) is offered with a "Copy" chip, never written
  to the phone clipboard silently.

## 9. Errors

| Case | Client shows |
|---|---|
| `enabled` false | "Remote desktop is off on this Mac. Turn it on in Fondation Settings on the Mac." |
| Helper not running or socket missing | "The Mac helper is not running." with retry |
| Screen Recording or Accessibility missing | "The Mac needs Screen Recording and Accessibility for Fondation's helper." |
| Consent denied or timed out | "Request declined on the Mac." |
| Mac locked | "The Mac is locked." |
| Stopped from the Mac | "Session ended on the Mac." |

## 10. Tests

- Rust (`desktop.rs`): a fake helper on a temporary Unix socket. Settings default off and
  persistence; tunnel refused on settings; disabled stream closes with `disabled`; hello token;
  consent granted and denied; multi viewer rate combination; format replay to a late viewer;
  stale frame drop and lag skip to keyframe; stop all; input validation and clamping.
- Swift helper (`ComputerHelperCoreTests`): frame packing, command decoding, coordinate mapping,
  key flags.
- FondationKit: packet parsing (format HEVC and H.264, frame), `DesktopKeyMap`, trackpad gesture
  to command mapping.
- Manual: iPad simulator against the real Mac, then a device over the relay. Shut the simulator
  down after.

## 11. Implementation notes (phase 1)

Decisions taken during implementation, binding for the three parts:

- Daemon: `crates/fondation-remote/src/desktop/` (`mod.rs`, `hub.rs`, `hub/sessions.rs`,
  `protocol.rs`, `settings.rs`, `tests.rs`). Helper: `ComputerHelperCore/Desktop/` plus
  `DesktopConsentPanel.swift` and `DesktopIndicator.swift` in the app target. Client:
  `FondationKit/Desktop*.swift`, `RemoteDesktopView.swift`, `FondationAPI+Desktop.swift`,
  `MobileRemoteDesktop.swift`, `SettingsRemoteDesktop.swift` (a section of the Devices settings
  page, not a new tab).
- A key code outside 0 to 127 and a clipboard over 256 KiB are dropped, not clamped or truncated.
- A frame older than 250 ms is never sent, keyframes included. Age is measured from arrival at
  the daemon; the helper's capture time is `CLOCK_UPTIME_RAW` microseconds.
- One capture: the last `display` choice and any live viewer asking `h264` apply to all viewers.
- The helper applies the daemon peer check of `imessage_*` to `desktop.sock`: only the signed app
  daemon connects. A `cargo run` daemon or an unsigned helper build is refused.
- Injected events carry their own marker (`DesktopInputMarker`, not the bots' `EventSynth`
  marker), so a remote human is not taken for a bot, and the consent panel ignores injected clicks
  (a connected viewer cannot approve another device). The panel is excluded from capture.
- Scroll: `dy` to wheel 1, `dx` to wheel 2, no inversion (natural direction).
- Trackpad mode keeps a client side estimate of the cursor (display sizes in points from
  `hello`); the first touch sends one absolute `pointer move` to it. A single tap waits 0.28 s to
  tell it from a double tap. "Paste to Mac" sets the clipboard then sends Cmd+V.
- Private pasteboard content (password managers) is never sent.
- Cursor position (kind 4, helper to daemon to viewer): u16 x and u16 y big endian, 0 to 65535
  over the captured display, polled at 15 Hz and sent only on change, nothing when the cursor is
  on another display. The daemon keeps the last one and replays it to a late viewer after the
  format. The trackpad estimate takes it only at rest (no finger, no pending tap, last contact
  older than 0.35 s), so the first touch no longer jumps the pointer.
- Per device control through Fondation Connect: the tunnel listener maps each loopback stream's
  local port to the device of the mux session that opened it and tags the request with
  `TunnelDevice` (verified id and name). `desktop.json` holds `devices` (allowed, none by default,
  at most 32). A tunnel viewer whose device is not listed, or with no known device, is closed
  with `not_allowed`; a listed device is kept as a request (memory only, last 8) that the Mac
  settings offer to allow. Removing a device ends its sessions. The verified device name, not
  the `device` query value, is shown on the Mac. Local and API token viewers are not listed.
