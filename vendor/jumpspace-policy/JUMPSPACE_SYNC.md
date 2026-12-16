# jumpspace-policy (vendored)

Source: the Jumpspace repository, `crates/jumpspace-policy`, commit `ba31db6`
("feat(engine): capture agnostic video engine on the portable core, phase 3").

- `src/` is a byte for byte copy. Do not edit it here: change Jumpspace, then run
  `scripts/sync-jumpspace-policy.sh` and update the commit above.
- `Cargo.toml` is ours: the original inherits edition, version, licence and lints from the
  Jumpspace workspace, which Fondation does not have. Same values, written out.
- Why a copy and not a path dependency: Fondation's CI and release builds run without the
  Jumpspace checkout. The crate has no dependencies, so the copy builds alone.

What Fondation uses (`crates/fondation-remote/src/sim_stream.rs`):

| Jumpspace rule | Fondation use |
|---|---|
| `dirty::DirtyWeights` (bitrate split between tiles, spec 4.4.4) | Bitrate split between the devices of the Devices wall: each device is a tile of the wall canvas, a frame from a device dirties its tile |
| `dirty::DirtyWeights::needs_resplit` | When to move the encoders to new shares |
| `stream::KeyframePolicy` (keyframe coalescing, ruling R4) | One forced keyframe per 150 ms per device, whatever the number of viewers asking |
