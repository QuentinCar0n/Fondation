# Jumpspace concepts for Fondation's live device view

Date: 2026-12-15. Request: "use the concept of Jumpspace to see the devices in realtime".

Jumpspace is a separate project by the same maintainer (a local checkout, read only for this work, commit
`ba31db6`). It turns an iPad into a low latency display for a Mac: the Mac captures and encodes
its screen, the iPad decodes it and sends input back. Sources read: `README.md`, the portable
encoder spec (`docs/superpowers/specs/2026-12-13-jumpspace-portable-encoder.md`) and the crates
`jumpspace-policy`, `jumpspace-qos`, `jumpspace-engine` and `jumpspace-encode`.

## 1. What Jumpspace is made of

| Crate | Role | Depends on |
|---|---|---|
| `jumpspace-policy` | Pure decision rules ported from the Mac host's Swift: keyframe coalescing, send backlog, frame rate governor, predictive admission, refinement, **bitrate split between tiles** (`DirtyWeights`), LTR acks, content class. No clock, no I/O: times are `f64` seconds from the caller. 120 tests. | nothing |
| `jumpspace-encode` | Codec neutral `VideoEncoder` trait (asynchronous), `RecoveryPlanner` (keyframes and long term references for any LTR model), backend `Registry` (hardware first), openh264 software backend, Annex B split. | `jumpspace-proto` |
| `jumpspace-engine` | Capture agnostic video engine: the host hands it pictures, it opens the best encoder, asks admission, plans recovery, paces keyframes with `KeyframePolicy`, runs the governor and sends through `HostService`. One engine per tile. | `jumpspace-host-core`, `-encode`, `-policy` |
| `jumpspace-host-core`, `jumpspace-client-core` | Host and client sessions (pairing, admission, adaptive bitrate, reassembly, recovery requests), exposed to Swift through UniFFI. | `-net`, `-crypto`, `-proto`, `-qos`, `-region`, UniFFI |
| `jumpspace-net` | QUIC datagrams with pinned TLS (SPAKE2 PIN pairing), RaptorQ FEC, no jitter buffer, receiver driven rate control, L4S. | quinn (patched, vendored), raptorq |
| `jumpspace-region` | Canvas cell grid and the lossless `jsrc1` region codec for text and UI changes. | zstd, xxhash |
| `jumpspace-qos` | Thread QoS (user interactive) and the connection quality indicator (0 to 100 score, 0 to 4 bars, hysteresis). | libc |

## 2. How the Jumpspace model maps onto device streams

Jumpspace streams one screen cut into tiles, each tile with its own encoder, sharing one link.
A wall of devices is the same shape: **the wall is the canvas, each device is a tile**.

| Jumpspace | Fondation Devices wall |
|---|---|
| Canvas (the Mac screen) | The Devices wall (all running simulators and emulators) |
| Tile, one encoder per tile | Device, one `fondation-simstream` helper per device (VideoToolbox H.264) |
| Capture (ScreenCaptureKit, dirty rects) | Simulator framebuffer IOSurface, one frame per simulator frame callback (no dirty rects: a frame means "this device changed") |
| `DirtyWeights`: encoder bitrate split by each tile's share of the dirty area, smoothed (250 ms), floor with 2 tiles, back to equal when still | Wall bitrate split by how often each device changes: a frame from a device dirties its tile. An animating device gets the bits, a still one keeps the minimum |
| `needs_resplit`: move the encoders only when a share moved enough and not too often | Same rule: new shares at most every 500 ms and only for a 5 point move |
| `KeyframePolicy`: a burst of loss reports forces one keyframe per 150 ms, never one per report; a request inside the window is owed, not lost | One forced keyframe per device per 150 ms, however many viewers (wall tile, open view, iPad) join or lag at once |
| `FrameRateGovernor`, `EncodeRateStepper` (frame rate and scale ladder from encode and decode load) | Not used yet: the helper does not report encode times. Profiles do the coarse work (focus 60 fps, tile 15, peek 5) |
| `RecoveryPlanner`, LTR | Not used: recovery is a keyframe. LTR on VideoToolbox H.264 would make lag recovery cheaper |
| `jumpspace-region` lossless canvas | Not used: no damage rects from the simulator. Would give crisp text on still UI with tiny updates |
| `jumpspace-net` QUIC, FEC, receiver driven rate | Not used: Fondation Connect is WebSocket (relay or LAN). See section 4 |
| `jumpspace-qos` indicator | Not used yet: tiles show their measured fps. The indicator formula would give each tile bars from fps, RTT and freezes |

## 3. What Fondation reuses, directly or as a port

**Reused directly (Jumpspace code, unchanged):**

- `jumpspace-policy` is vendored byte for byte in `vendor/jumpspace-policy/src` (commit
  `ba31db6`, `scripts/sync-jumpspace-policy.sh` copies it again, `JUMPSPACE_SYNC.md` records the
  commit). Only its `Cargo.toml` is ours, because the original inherits from the Jumpspace
  workspace. It is a copy, not a path dependency, so Fondation's CI and release builds do not need
  the Jumpspace checkout. The crate passes Fondation's toolchain (Rust 1.99.1, the same as
  Jumpspace), clippy `-D warnings` and its 120 tests.
- `crates/fondation-remote/src/sim_stream.rs` calls it:
  - `DirtyWeights` (`new`, `frame`, `decay`, `weights`) and `DirtyWeights::needs_resplit` drive
    `WallSplit`, the per device bitrate of the wall.
  - `KeyframePolicy` (`request`, `due`, `deadline`) gates every forced keyframe of a device.

**Ported (Jumpspace ideas, Fondation code):**

- Per viewer requests combined by maximum (`combine_wants`): Jumpspace's frame rate arbiter
  idea (the stream runs at what its most demanding consumer needs), here across viewers of one
  device instead of across policies.
- The refresh frame rule: a device frame counts as activity only within 250 ms of that device's
  previous frame. Jumpspace's capture is continuous, so `DirtyWeights` reads every frame as
  change; a still simulator sends a lone refresh every second or two, which would swing the split.
- The wall split's own floor (400 kbit/s per device): Jumpspace's `tile_bitrates` floor
  (2 Mbit/s for a screen half) is too high for phone sized tiles.
- Profiles `focus`, `tile` and `peek` (fps, bitrate, scale): a static version of the governor's
  ladder. The open device keeps 60 fps; tiles run at 15 fps and 0.35 scale (8 fps, 0.25 over the
  relay); jump bar previews at 5 fps.

**Not reused, and why:**

- `jumpspace-engine` needs a `HostService` (Jumpspace's QUIC session with PIN pairing) and owns
  the send path. Fondation's viewers come through the daemon's WebSocket and the Connect relay, so
  the engine would bring a second transport and a second pairing. It is also in progress (phase 3
  is uncommitted in the Jumpspace tree).
- `jumpspace-encode`: the helper's VideoToolbox H.264 encoder already runs in the helper process
  (Swift). Moving it behind the `VideoEncoder` trait only pays once LTR recovery or another codec
  is wanted.
- `jumpspace-host-core`, `-client-core`, `-net`: UniFFI, a patched and vendored quinn, and a UDP
  path. Too heavy for `fondationd` today (see section 4 for when it pays).

## 4. Remote viewing from iPhone and iPad over Fondation Connect

- Today: the iPad or iPhone app opens the same `/api/devices/{id}/stream` WebSocket, directly on
  the LAN or through the Connect relay. Over the relay the tile profile drops to 8 fps at 0.25
  scale and 400 kbit/s, and the open device to 30 fps at 0.5 scale. A wall of four devices is
  then about 1.6 to 3 Mbit/s split by activity, plus the open device. A slow link (RTT over
  250 ms) lowers the open device to 20 fps once.
- Jumpspace's next step for this path: a direct UDP mode between the iPad and the Mac (LAN or
  Tailscale) with `jumpspace-net` (QUIC datagrams, RaptorQ FEC, receiver driven rate control)
  instead of TCP WebSocket. That removes head of line blocking on loss, the main cause of freezes
  on Wi-Fi. It needs `jumpspace-client-core` in the iOS app (UniFFI xcframework) and a pairing,
  which Fondation Connect already has (device approval), so the PIN step can be skipped.

## 5. Design of the Devices surface

- **Live wall** (`DeviceWallView`): every running device as a live tile, in a grid, at the top of
  the Devices panel (Mac) and of the Devices screen (iPhone, iPad). Each tile shows the screen,
  the device name, its runtime, the foreground app, the measured fps and the last agent action
  (red when it failed). A tile off screen (lazy grid) closes its stream.
- **Click to focus**: a tile opens the device at full rate with touch, typing and the control rail.
- **Jump bar** (`DeviceJumpBar`): above the open device, every running device as a live mini
  preview. One click jumps to it, ⌃⌥← and ⌃⌥→ step through them, the grid button goes back to
  the wall. Shown when two or more devices run.
- **Multi stream QoS**: each device has one encoder whatever the number of viewers. It encodes at
  the most demanding viewer's request; tiles share the wall budget by activity (Jumpspace's
  `DirtyWeights`); keyframes are coalesced (Jumpspace's `KeyframePolicy`).
- **Real hardware**: see `real-hardware.md`. The public path (CoreMediaIO screen capture) needs a
  USB cable and camera permission; it is not shipped.

## Sources

- Jumpspace repository: `README.md`, `docs/superpowers/specs/2026-12-13-jumpspace-portable-encoder.md`,
  `crates/jumpspace-policy/src/{dirty,stream}.rs`, `crates/jumpspace-engine/src/lib.rs`,
  `crates/jumpspace-qos/src/indicator.rs`.
- Fondation: `crates/fondation-remote/src/sim_stream.rs`, `crates/fondation-remote/src/simstream.swift`,
  `apple/Packages/FondationKit/Sources/FondationKit/DeviceVideoStream.swift`, `DeviceWall.swift`.
