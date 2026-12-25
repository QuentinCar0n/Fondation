import AppKit
import FondationKit
import SwiftUI

// MARK: - Frame probe (Debug builds only)

/// Main-thread hitches per transition, for the fluidity proof (design/e2e, scenario ZM2). Debug builds
/// only, and only when the environment sets `FONDATION_FRAME_PROBE=<json file>`: each transition
/// (`mark`) opens a window of `FONDATION_FRAME_PROBE_WINDOW_MS` (default 700 ms) during which a display
/// link times every frame; a frame longer than 1.5 times the display's period counts as a hitch. The file
/// holds one row per transition, rewritten as each window closes, with the end and the length of each late frame, and of each
/// write of unsent words (`DeviceStore`) on the main thread, in ms after the action. In Release, `mark` is an empty
/// function and nothing else exists. The scroll wheel is a transition of its own, `scroll`: from its first event to one
/// window after the last (scenario ART6).
enum MacFrameProbe {
    @MainActor static func mark(_ name: String) {
        #if DEBUG
        MacFrameProbeRecorder.shared?.mark(name)
        #endif
    }
}

#if DEBUG
@MainActor
final class MacFrameProbeRecorder: NSObject {
    static let shared: MacFrameProbeRecorder? = {
        guard let path = ProcessInfo.processInfo.environment["FONDATION_FRAME_PROBE"], !path.isEmpty else { return nil }
        return MacFrameProbeRecorder(path: path)
    }()

    private let url: URL
    private let windowMs: Double
    private var link: CADisplayLink?
    private var rows: [[String: Any]] = []
    private var name: String?
    private var started: CFTimeInterval = 0
    private var last: CFTimeInterval = 0
    private var frames: [(end: Double, ms: Double)] = []
    private var writes: [[String: Any]] = []
    private var period: Double = 1000.0 / 60.0
    private var token = 0
    /// First message from the home (issue #26): when the chat took the window, after the Return.
    private var chatMs: Double?

    private init(path: String) {
        url = URL(fileURLWithPath: path)
        windowMs = Double(ProcessInfo.processInfo.environment["FONDATION_FRAME_PROBE_WINDOW_MS"] ?? "") ?? 700
        super.init()
        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated { self?.wheel() }
            return event
        }
        DeviceStore.onWrite = { [weak self] file, ms in
            guard let self, self.name != nil else { return }
            self.writes.append(["file": file, "end": Self.tenth((CACurrentMediaTime() - self.started) * 1000), "ms": (ms * 100).rounded() / 100])
        }
    }

    /// A scroll during another transition belongs to that one.
    private func wheel() {
        if name == nil { mark("scroll") } else if name == "scroll" { closeLater() }
    }

    func mark(_ name: String) {
        // The chat arrives during the first message's own window: same transition, 700 ms more.
        if self.name == "home-first-message", name == "home-to-chat" {
            chatMs = (CACurrentMediaTime() - started) * 1000
            closeLater()
            return
        }
        if self.name != nil { finish() }
        self.name = name
        chatMs = nil
        started = CACurrentMediaTime()
        // The first interval runs from the action itself: the body work it starts is part of it.
        last = started
        frames = []
        writes = []
        if link == nil, let screen = NSScreen.main {
            let l = screen.displayLink(target: self, selector: #selector(tick(_:)))
            l.add(to: .main, forMode: .common)
            link = l
        }
        link?.isPaused = false
        closeLater()
    }

    private func closeLater() {
        token += 1
        let mine = token
        DispatchQueue.main.asyncAfter(deadline: .now() + windowMs / 1000) { [weak self] in
            guard let self, self.token == mine else { return }
            self.finish()
        }
    }

    @objc private func tick(_ l: CADisplayLink) {
        let expected = (l.targetTimestamp - l.timestamp) * 1000
        if expected > 1 { period = expected }
        // A frame's timestamp is its vsync, which may precede the mark: only time after it counts.
        let now = max(l.timestamp, last)
        if last > 0, now > last { frames.append(((now - started) * 1000, (now - last) * 1000)) }
        last = now
    }

    private static func tenth(_ ms: Double) -> Double { (ms * 10).rounded() / 10 }

    private func finish() {
        guard let name else { return }
        link?.isPaused = true
        let budget = period * 1.5
        let hitches = frames.filter { $0.ms > budget }
        let sorted = frames.map(\.ms).sorted()
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        rows.append([
            "transition": name,
            "frames": frames.count,
            "period_ms": (period * 100).rounded() / 100,
            "hitches": hitches.count,
            "hitch_ms": Self.tenth(hitches.reduce(0) { $0 + ($1.ms - period) }),
            "late": hitches.map { ["end": Self.tenth($0.end), "ms": Self.tenth($0.ms)] },
            "writes": writes,
            "max_frame_ms": Self.tenth(sorted.last ?? 0),
            "p95_frame_ms": Self.tenth(p95),
            "window_ms": windowMs,
            "total_ms": Self.tenth(sorted.reduce(0, +)),
            "chat_ms": chatMs.map { Self.tenth($0) as Any } ?? NSNull(),
            "at": (started * 1000).rounded() / 1000,
        ])
        self.name = nil
        if let data = try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
#endif

/// Marks each window-level transition for the frame probe (Debug builds with FONDATION_FRAME_PROBE only).
struct TransitionProbeMarks: ViewModifier {
    let threadId: String?
    let page: String?
    let settings: Bool
    let sidebar: Bool
    let rightPanel: Bool

    func body(content: Content) -> some View {
        #if DEBUG
        content
            .onChange(of: threadId) { (old: String?, new: String?) in Self.markChat(from: old, to: new) }
            .onChange(of: page) { (old: String?, new: String?) in Self.markPage(from: old, to: new) }
            .onChange(of: settings) { (_: Bool, open: Bool) in MacFrameProbe.mark(open ? "open-settings" : "close-settings") }
            .onChange(of: sidebar) { (_: Bool, open: Bool) in MacFrameProbe.mark(open ? "show-sidebar" : "hide-sidebar") }
            .onChange(of: rightPanel) { (_: Bool, open: Bool) in MacFrameProbe.mark(open ? "show-right-panel" : "hide-right-panel") }
        #else
        content
        #endif
    }

    #if DEBUG
    // Outside `body`: with these in it, Xcode 26.6 (CI) gave up type-checking the expression.
    private static func markChat(from old: String?, to new: String?) {
        if old == nil { MacFrameProbe.mark("home-to-chat"); return }
        MacFrameProbe.mark(new == nil ? "chat-to-home" : "chat-to-chat")
    }

    private static func markPage(from old: String?, to new: String?) {
        if let new { MacFrameProbe.mark("open-" + new); return }
        MacFrameProbe.mark("close-" + (old ?? ""))
    }
    #endif
}
