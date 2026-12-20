import AppKit
import FondationKit
import QuartzCore
import SwiftUI

/// Settings scroll bench, run inside the app (design/perf/settings-scroll-2026-12-20.md).
///
/// Inert unless `FONDATION_PERF_SETTINGS=<output.json>` is set. Release builds keep the variable
/// only with `FONDATION_ALLOW_TEST_HOOKS=1`; launch with `FONDATION_SETTINGS=1` so Settings opens.
/// For every page (`FONDATION_PERF_SETTINGS_PAGES=general,agents,...`, default: every page of the
/// current mode): open it, wait for its data, measure 3 s idle (main run loop busy time: timers and
/// store updates that redraw the page while nobody scrolls), then scroll it down and back up at
/// 1500 pt/s, the speed of a brisk trackpad swipe, frame by frame with the display link.
/// `FONDATION_PERF_EXIT=1` quits afterwards.
@MainActor
enum SettingsPerfProbe {
    /// Asks the open Settings window to show a page (slug of `SettingsDestination`).
    static let showPage = Notification.Name("fondation.perf.settings.page")

    private static var started = false

    static func startIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard !started, let path = env["FONDATION_PERF_SETTINGS"], !path.isEmpty else { return }
        started = true
        let pages = env["FONDATION_PERF_SETTINGS_PAGES"].map { $0.split(separator: ",").map(String.init) }
            ?? SettingsDestination.allCases.map(\.slug)
        Task { await run(pages: pages, output: URL(fileURLWithPath: path)) }
    }

    /// The Settings content column: the widest scroll view that is not the window's sidebar or the
    /// Settings navigation (232 pt), with the tallest document.
    private static func settingsScroller() -> ScrollDriver? {
        var best: NSScrollView?
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView, s.frame.width > 600,
               (s.documentView?.frame.height ?? 0) > (best?.documentView?.frame.height ?? 0) { best = s }
            v.subviews.forEach(walk)
        }
        for w in NSApp.windows where w.isVisible { if let c = w.contentView { walk(c) } }
        return best.map(ScrollDriver.init)
    }

    private static func run(pages: [String], output: URL) async {
        let frames = FrameRecorder()
        let loop = RunLoopBusyRecorder()
        frames.start()
        loop.start()
        // Settings opens 1.5 s after launch (FONDATION_SETTINGS=1); let the store load first.
        try? await Task.sleep(for: .seconds(6))
        var results: [String: Any] = [:]
        for slug in pages {
            NotificationCenter.default.post(name: showPage, object: slug)
            try? await Task.sleep(for: .seconds(2.5))
            guard let scroller = settingsScroller() else { results[slug] = ["error": "no scroll view"]; continue }
            _ = scroller.scroll(by: -1_000_000)
            try? await Task.sleep(for: .seconds(0.5))
            loop.reset()
            try? await Task.sleep(for: .seconds(3))
            var page: [String: Any] = ["idle_main_busy": loop.summary()]
            frames.reset()
            loop.reset()
            let speed: CGFloat = 1500
            let start = CACurrentMediaTime()
            var last = start
            var direction: CGFloat = 1
            var travelled: CGFloat = 0
            while CACurrentMediaTime() - start < 12 {
                await frames.next()
                let now = CACurrentMediaTime()
                let moved = scroller.scroll(by: speed * CGFloat(now - last) * direction)
                last = now
                travelled += abs(moved)
                if abs(moved) < 0.5 {
                    if direction > 0 { direction = -1 } else { break }
                }
            }
            var scroll = frames.summary()
            scroll["main_busy"] = loop.summary()
            scroll["travelled_pt"] = Int(travelled)
            scroll["content_height_pt"] = Int(scroller.contentHeight)
            page["scroll"] = scroll
            results[slug] = page
            if let data = try? JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: output.appendingPathExtension("partial"))
            }
        }
        frames.stop()
        loop.stop()
        results["refresh_hz"] = frames.refreshHz
        if let data = try? JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: output)
        }
        if ProcessInfo.processInfo.environment["FONDATION_PERF_EXIT"] == "1" { exit(0) }
    }
}
