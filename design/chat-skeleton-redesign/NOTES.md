# Chat skeleton redesign (iOS, 2026-12-16)

## What changed

- `apple/Apps/FondationMobile/Sources/MobileThreadConnectionStatus.swift`: `MobileThreadSkeleton` rewritten,
  plus a new `MobileThreadSkeletonOverlay` host.
- `apple/Apps/FondationMobile/Sources/MobileShell.swift`: the "loading" timeline row is now a 1 pt empty row
  (it no longer holds the skeleton or the "Opening thread..." label). `threadView` puts the skeleton in an
  overlay over the timeline while `store.currentPage` is not this thread's page.

## Design

- The skeleton fills the whole timeline area, from below the navigation bar down to just above the floating
  composer stack (`mobileFloatingBottomInset` + 16 pt). It is anchored at the bottom like the real feed:
  the newest turn sits right above the composer, older turns go up and fade out over the top 22 %.
- Rhythm: user bubbles on the right (1 or 2 lines), assistant paragraphs on the left with varied line
  widths, tool-call rows (glyph, label, trailing detail), one code block card. The pattern repeats upward
  as many times as the height needs, so iPhone, iPad and split view are all filled. It centers in the
  reading column (`colWidth`, max 736 pt) like the real rows.
- The visible "Opening thread..." label is gone. VoiceOver reads "Opening thread, Loading conversation".
- Colors come from `MStyle.fg` at low alpha, so the default, Claude and Codex palettes all work. The iOS app forces
  dark mode (`MobileNativeRoot.swift`, `.preferredColorScheme(.dark)`), so there is no light iOS variant
  to capture.
- Shimmer: one wide, soft gradient (no hard edge) that crosses the screen in 2.2 s, under the same mask
  as the shapes. Reduce Motion removes it; the shapes stay still.

## Cost

All shapes are static and drawn once, as a single mask whose alpha encodes each tone. Under the mask:
a flat tint and the sweep, moved by one repeating offset animation. No TimelineView, no per-frame body,
no per-row state. Nothing is added to the timeline's rows, so TimelinePerf / ChatPerfProbe paths do not
change once the page is loaded (the overlay is removed).

## Crossfade and flash

- The overlay starts at opacity 0 and only fades in (0.25 s) after 150 ms, so a page that arrives in
  under 150 ms never shows a skeleton.
- When the page arrives, the overlay leaves with an opacity transition (0.22 s ease-out). The real feed is
  laid out underneath already (the overlay never takes part in the collection's layout), so there is no
  layout jump. The animation is scoped to the overlay, not to the feed.
- Not captured on video: the simulator run used a dead daemon URL so the page never arrives. The
  crossfade was checked by reading the code path only.

## Screenshots

- `before-device-iphone-opening-thread.png`: the user's device screenshot (old skeleton, top half only).
- `after-ios-iphone-default-dark.png`, `after-ios-iphone-claude-dark.png`, `after-ios-iphone-codex-dark.png`:
  iPhone simulator, test copy with its own bundle id (`com.ultra.fondation.mobile.skeletontest`), daemon
  URL `http://127.0.0.1:47819` (nothing listens there), `-FONDATION_THREAD thr_skeletondemo`,
  `-FONDATION_TEST_THREAD_LOAD_DELAY_MS 600000`, theme via `-fondation.theme <id>`. The "Can't reach Mac"
  card comes from the dead daemon URL and belongs to the reconnect work, not to this change.

Mac: FondationMac has no thread-open skeleton, so nothing changed there.
