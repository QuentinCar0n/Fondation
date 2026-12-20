# Top dots at launch (2026-12-15)

User report: "when I open the software I have an issue there, it's having a top 3 dots display issue" (no screenshot).

## Mac: traffic lights jump to the top-left corner (found and fixed)

Repro: Debug copy (`com.ultra.fondation.mac.topdots`) against a throwaway daemon, system appearance Dark,
daemon setting `theme = "light"`. About 1 s after launch the settings arrive, `.preferredColorScheme` switches
the window from dark to light, AppKit lays out its title bar again at the default 28 pt height and the three
traffic lights move up to the corner (centre about 7 pt from the top instead of 26 pt). They no longer line up
with the sidebar toggle and the "Fondation Ultra" wordmark, and they stay there: `TrafficLights` only re-applied
its layout on resize, exit full screen and become key. The same happens whenever the theme setting does not
match the system appearance (light theme on a dark Mac, or dark theme on a light Mac), and when the theme is
changed while the app is open.

With theme "system" (baseline) the lights are placed correctly from the first frame.

- Before: `mac-before-launch-frames.png` (24 frames, 150 ms apart), `mac-before-full.png`
- After: `mac-after-launch-frames.png`, `mac-after-full.png`
- Side by side, zoomed: `mac-zoom-before-after.png`
- Baseline, theme "system": `mac-baseline-dark-launch-frames.png`

Fix (`apple/Apps/FondationMac/Sources/MacChrome.swift`, `TrafficLights.install`): also re-apply the layout
after AppKit's own pass when the title bar container frame changes (`NSView.frameDidChangeNotification`) and
when the window's `effectiveAppearance` changes (KVO). Checked: no layout loop (`sample` shows no
`TrafficLights` frames when idle), lights stay centred through launch, full screen enter/exit, minimise and
theme changes.

Note: the frames where the window dims (Settings or Usage sheet open) were caused by another agent driving
Fondation windows through Accessibility during the capture, not by the launch.

## iPad (not captured)

No simulator named "iPad" exists on this Mac (only "iPhone", "iPhone Duo", "Apple Watch"), and creating one is
not allowed, so there is no iPad capture. Code review: the iPad layout (`MobileNativeRoot`,
`MobileScreensIPadChatsSplit`) uses system navigation bars for its headers (no custom header that ignores the
top safe area at launch), so the iPadOS window controls and the "..." multitasking control are placed by the
system. Only the in-app browser and local preview hide the navigation bar, and they are not on screen at launch.
