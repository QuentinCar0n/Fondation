# Devices in real time (Jumpspace concepts)

Date: 2026-12-15.

- `jumpspace-analysis.md`: what Jumpspace is, how its engine maps onto device streams, and what
  Fondation reuses directly or ports.
- `real-hardware.md`: real iPhone and iPad screens (CoreMediaIO), why they are not shipped yet.
- `bench/stream-bench.swift`: measures N live streams of a daemon (fps, kbit/s, capture to
  client delay). `bench/cmio-probe.swift`: lists the capture devices (observe only).
- Captures: `wall-mac.png` (the Live devices wall), `open-jumpbar-mac.png` (an open device with the
  jump bar), `jump-to-duo-mac.png` (after a jump), `wall-jump-demo.mp4` (wall, open, jump, back to
  the wall). They come from a small demo host that shows the real `DeviceWallView` and
  `DeviceSurfaceView` against a throwaway daemon. The Mac app itself was not launched, because its
  Debug bundle id shares the user's defaults domain.

## What was built

- **Live wall** (`DeviceWallView`, `apple/Packages/FondationKit/Sources/FondationKit/DeviceWall.swift`):
  every running device as a live tile at the top of the Devices panel (Mac) and the Devices screen
  (iPhone, iPad). Each tile shows the screen, name, system version, foreground app, measured fps
  and the last agent action. A click opens the device.
- **Jump bar** (`DeviceJumpBar`): above an open device when two or more run. Each device is a
  live mini preview. One click jumps, ⌃⌥← and ⌃⌥→ step, and the grid button goes back to the wall.
- **Stream profiles** (`DeviceVideoStream.Profile`): focus 60 fps, 0.75 scale, 8 Mbit/s (30 fps,
  0.5 scale, 1.5 Mbit/s over the relay); tile 15 fps, 0.35 scale, 1.2 Mbit/s (8 fps, 0.25,
  400 kbit/s over the relay); peek 5 fps, 0.25 scale, 400 kbit/s.
- **Daemon** (`crates/fondation-remote/src/sim_stream.rs`):
  - One encoder per device whatever the number of viewers. It runs at the highest request of its
    viewers and falls back when one leaves.
  - Tiles share the wall budget with Jumpspace's `DirtyWeights`: the wall is a canvas and each
    device one tile. A frame from a device counts as activity only within 250 ms of its previous
    frame, so the lone refresh frames of a still simulator do not move the split.
  - Keyframes go through Jumpspace's `KeyframePolicy`: at most one forced keyframe per device per
    150 ms. A request inside the window is owed and served at the end of the window.
- **Jumpspace code**: `vendor/jumpspace-policy` is a byte for byte copy of the Jumpspace crate
  (commit `ba31db6`), synced with `scripts/sync-jumpspace-policy.sh`.

## Measurements

Setup: Mac host, throwaway debug `fondationd` on port 7591, `stream-bench` on the same Mac (the
delay is from the helper's capture timestamp to the bench receiving the frame; both read
`CLOCK_UPTIME_RAW`). Devices: the "iPhone" and "iPhone Duo" simulators, used by other agents and
mostly still, and the "Apple Watch" simulator, animated by touch drags. The other agents' iPhones
were only watched, never touched. Each run lasts 10 to 15 s after a 3 s warm-up.

| Scenario | Streams | Animated device | Its fps | Delay p50 / p95 | Still devices |
|---|---|---|---|---|---|
| A. One focused view | 1 | Watch, focus 60 fps | 40.2 fps, 760 kbit/s | 2.0 / 2.5 ms | |
| B. Wall of 3 tiles | 3 | Watch tile (15 fps cap) | 11.6 fps, 157 kbit/s | 1.9 / 2.1 ms | 0.5 fps, 0 to 23 kbit/s, 2.9 to 4.3 ms |
| C. Wall + the Watch also open | 4 | Watch (tile and focus share one encoder) | 39.5 fps, 805 kbit/s | 2.0 / 5.4 ms (focus) | 0.5 fps |
| D. 3 tiles + 3 peeks + Watch open | 7 | Watch | 46.9 fps, 1057 kbit/s on each of its 3 streams | 2.2 / 4.8 ms (focus) | 0.5 to 14 fps, 2.8 to 3.2 ms p50 |
| E. Relay tiles (8 fps, 0.25 scale) | 3 | Watch tile | 7.3 fps, 91 kbit/s | 2.4 / 2.6 ms | 0.5 to 5.8 fps |

- The Watch simulator itself tops out around 40 to 47 fps during the drags: that is its frame
  rate, not the pipeline's. The earlier measurement on an iPhone (56 fps, about 5 ms) still stands
  for the focused view.
- Wall split with the Watch animated and both iPhones still (budget 3 x 1.2 = 3.6 Mbit/s plus the
  Watch's own): about 3.2 Mbit/s to the Watch, 400 kbit/s (the floor) to each still iPhone. Before
  the refresh frame rule, lone refreshes made still devices swing between 0.8 and 2 Mbit/s.
- CPU during scenario D: the animated Watch's helper 2.8 %, the debug daemon 1.8 %, the helpers of
  the still devices 0 to 0.1 %.
- Scale follows the request: the iPhone encoder went from 1206x2622 to 422x916 when only tiles
  watched it.

## Not measured

- The iPad or iPhone app over the Connect relay (no relay set up for the throwaway daemon). The
  relay profile was measured locally (scenario E) for its frame rate and bitrate only.
- Real devices (no USB cable, see `real-hardware.md`).
- Android emulators (no `adb` on this Mac). Android tiles use JPEG frames every 350 ms (1 s in
  the jump bar), not H.264.
