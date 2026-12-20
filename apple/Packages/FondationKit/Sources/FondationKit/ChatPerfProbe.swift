import Foundation
import QuartzCore
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Chat performance bench, run inside the app (design/perf/chat-perf-2026-12-15.md).
///
/// Inert unless `FONDATION_PERF_PROBE=<output.json>` is set (environment, or launch argument
/// `-FONDATION_PERF_PROBE <path>` on iOS). Release Mac builds keep the variable only with
/// `FONDATION_ALLOW_TEST_HOOKS=1`. The daemon must be a throwaway one seeded by
/// `scripts/perf/seed_long_thread.py` ("Perf: long thread", "Perf: short thread").
///
/// Scenario, every step measured with the display link and a main run loop observer:
/// 1. open the short thread, then the long one (time to data, first paint, settled);
/// 2. switch between them five times;
/// 3. load every older page of the long thread, then fling through it to the top and back;
/// 4. stream a long reply into the long thread while a main-queue ping stands in for typing.
/// Results are written as JSON to the output path; `FONDATION_PERF_EXIT=1` quits afterwards.
@MainActor
public final class ChatPerfProbe {
    public static func startIfRequested(store: FondationStoreViewModel) {
        guard shared == nil, let path = setting("FONDATION_PERF_PROBE"), !path.isEmpty else { return }
        let probe = ChatPerfProbe(store: store, output: URL(fileURLWithPath: path))
        shared = probe
        Task { await probe.run() }
    }

    nonisolated static func setting(_ key: String) -> String? {
        if let value = ProcessInfo.processInfo.environment[key] { return value }
        #if DEBUG
        return UserDefaults.standard.string(forKey: key)
        #else
        // Release: a launch argument (`-FONDATION_PERF_PROBE <path>`, iOS bench runs) counts; a value
        // left in the app's saved defaults never starts the bench (or its exit) on a real run.
        return UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[key] as? String
        #endif
    }

    private static var shared: ChatPerfProbe?
    private let store: FondationStoreViewModel
    private let output: URL
    /// Written after every phase too, so a run cut short still leaves the phases it finished.
    private var results: [String: Any] = [:] {
        didSet {
            if let data = try? JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: output.appendingPathExtension("partial"))
            }
        }
    }
    private let frames = FrameRecorder()
    private let loop = RunLoopBusyRecorder()

    private init(store: FondationStoreViewModel, output: URL) {
        self.store = store
        self.output = output
    }

    private func run() async {
        frames.start()
        loop.start()
        results["platform"] = Self.platform
        results["build"] = Self.buildKind
        guard await waitFor(seconds: 30, { self.store.shell != nil }),
              let shell = store.shell,
              let long = shell.activeThreads.first(where: { $0.title == "Perf: long thread" }),
              let short = shell.activeThreads.first(where: { $0.title == "Perf: short thread" }) else {
            results["error"] = "no seeded perf threads on \(store.baseURL)"
            finish()
            return
        }
        try? await Task.sleep(for: .seconds(2))
        results["refresh_hz"] = frames.refreshHz

        results["open_short"] = await open(short.id)
        try? await Task.sleep(for: .seconds(1))
        results["open_long"] = await open(long.id)
        results["memory_mb_long_first_page"] = Self.footprintMB()
        try? await Task.sleep(for: .seconds(1))

        // `FONDATION_PERF_ONLY=stream`: only the streamed reply, `FONDATION_PERF_STREAM_RUNS` times (default 3).
        if Self.setting("FONDATION_PERF_ONLY") == "stream" {
            let runs = Int(Self.setting("FONDATION_PERF_STREAM_RUNS") ?? "") ?? 3
            var all: [[String: Any]] = []
            for i in 0..<max(1, runs) {
                let r = await streamReply(threadId: long.id)
                all.append(r)
                results["stream_runs"] = all
                if i == 0 { results["stream"] = r }
            }
            finish()
            return
        }

        var switches: [Double] = []
        for i in 0..<10 {
            let r = await open(i % 2 == 0 ? short.id : long.id)
            switches.append(r["first_paint_ms"] as? Double ?? 0)
        }
        results["switch_first_paint_ms"] = Self.stats(switches)

        // Usual case: the first page of the long thread.
        results["scroll_first_page"] = await fling(seconds: 20)
        results["stream"] = await streamReply(threadId: long.id)

        // Reading back: five older pages, then the whole thread (stress).
        var pageMs: [Double] = []
        for _ in 0..<5 { if let ms = await loadOlderPage(long.id) { pageMs.append(ms) } }
        results["older_page_ms"] = Self.stats(pageMs)
        results["loaded_items_6_pages"] = store.currentPage?.items.count ?? 0
        results["scroll_6_pages"] = await fling(seconds: 30)
        let loadStart = CACurrentMediaTime()
        while await loadOlderPage(long.id) != nil {}
        results["load_all_pages_ms"] = Self.ms(CACurrentMediaTime() - loadStart)
        results["loaded_items"] = store.currentPage?.items.count ?? 0
        try? await Task.sleep(for: .seconds(2))
        results["memory_mb_long_all_pages"] = Self.footprintMB()
        results["scroll_all"] = await fling(seconds: 40)
        results["memory_mb_after_scroll"] = Self.footprintMB()
        finish()
    }

    // MARK: Steps

    /// Opens a thread the way the sidebar does; first paint is the second frame after its page lands.
    private func open(_ id: String) async -> [String: Any] {
        let t0 = CACurrentMediaTime()
        loop.reset()
        frames.reset()
        store.selectedThreadId = id
        #if os(iOS)
        // The iPhone shows a thread through its navigation path (MobileNativeRoot `replaceTopThread`).
        NotificationCenter.default.post(name: Notification.Name("fondation.mobile.replaceThread"), object: id)
        #endif
        Task { await store.loadThread(id) }
        while store.currentPage?.thread.id != id, CACurrentMediaTime() - t0 < 10 {
            await frames.next()
        }
        let data = CACurrentMediaTime()
        await frames.next()
        await frames.next()
        let paint = CACurrentMediaTime()
        // Settled: five frames in a row on budget.
        var onBudget = 0
        while onBudget < 5, CACurrentMediaTime() - t0 < 5 {
            let gap = await frames.nextInterval()
            onBudget = gap <= frames.budget * 1.5 ? onBudget + 1 : 0
        }
        return [
            "data_ms": Self.ms(data - t0),
            "first_paint_ms": Self.ms(paint - t0),
            "settled_ms": Self.ms(CACurrentMediaTime() - t0),
            "max_main_busy_ms": Self.ms(loop.maxBusy),
        ]
    }

    /// One "Load earlier turns" page, timed to the second frame after it lands; nil at the start.
    private func loadOlderPage(_ id: String) async -> Double? {
        guard let page = store.currentPage, page.thread.id == id, page.hasEarlier, let gap = page.gapBeforeOrdinal else { return nil }
        let t0 = CACurrentMediaTime()
        let before = page.items.count
        Task { await store.loadThread(id, includeDiff: false, beforeOrdinal: gap) }
        while (store.currentPage?.items.count ?? 0) <= before, CACurrentMediaTime() - t0 < 10 { await frames.next() }
        await frames.next()
        await frames.next()
        return Self.ms(CACurrentMediaTime() - t0)
    }

    private func fling(seconds: Double) async -> [String: Any] {
        guard let scroller = ScrollDriver.timeline() else { return ["error": "no timeline scroll view"] }
        scroller.toBottom()
        try? await Task.sleep(for: .seconds(1))
        frames.reset()
        loop.reset()
        let speed: CGFloat = 6000 // pt per second, a fast fling
        let start = CACurrentMediaTime()
        var last = start
        var direction: CGFloat = -1
        var travelled: CGFloat = 0
        while CACurrentMediaTime() - start < seconds {
            await frames.next()
            let now = CACurrentMediaTime()
            let step = speed * CGFloat(now - last) * direction
            last = now
            let moved = scroller.scroll(by: step)
            travelled += abs(moved)
            if abs(moved) < 0.5 {
                if direction < 0 { direction = 1 } else { break }
            }
        }
        var r = frames.summary()
        r["duration_s"] = ((CACurrentMediaTime() - start) * 10).rounded() / 10
        r["travelled_pt"] = Int(travelled)
        r["content_height_pt"] = Int(scroller.contentHeight)
        r["main_busy"] = loop.summary()
        scroller.toBottom()
        try? await Task.sleep(for: .seconds(1))
        return r
    }

    private func streamReply(threadId: String) async -> [String: Any] {
        ScrollDriver.timeline()?.toBottom()
        try? await Task.sleep(for: .seconds(1))
        let text = "/echo " + Self.streamBody
        frames.reset()
        loop.reset()
        let typing = MainQueueLatency()
        let cpu0 = Self.cpuSeconds()
        let bytes0 = store.wsBytesReceived
        let t0 = CACurrentMediaTime()
        await store.sendTurn(text: text, threadId: threadId, provider: "replay")
        typing.start()
        _ = await waitFor(seconds: 5) { self.store.currentPage?.thread.runState.isWorking == true }
        _ = await waitFor(seconds: 90) { self.store.currentPage?.thread.runState.isWorking == false }
        let wall = CACurrentMediaTime() - t0
        typing.stop()
        let finalText = store.currentPage?.items.last(where: { $0.kind.type == "assistant_message" })?.kind.text
        var r = frames.summary()
        r["wall_s"] = (wall * 10).rounded() / 10
        r["cpu_percent"] = ((Self.cpuSeconds() - cpu0) / wall * 1000).rounded() / 10
        r["main_busy"] = loop.summary()
        r["typing_queue_delay_ms"] = typing.summary()
        r["reply_complete"] = finalText?.count == Self.streamBody.count
        r["memory_mb"] = Self.footprintMB()
        // Event socket bytes received during the reply (whole items or appended text).
        r["ws_kb"] = Double((store.wsBytesReceived - bytes0) / 100) / 10
        r["stream_mode"] = ChatPerfFlags.legacy ? "legacy" : (ChatPerfFlags.streamBaseline ? "baseline" : "new")
        return r
    }

    private func finish() {
        frames.stop()
        loop.stop()
        if let data = try? JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: output)
            print("ChatPerfProbe: wrote \(output.path)")
        }
        if Self.setting("FONDATION_PERF_EXIT") == "1" { exit(0) }
    }

    private func waitFor(seconds: Double, _ cond: @MainActor () -> Bool) async -> Bool {
        let end = CACurrentMediaTime() + seconds
        while CACurrentMediaTime() < end {
            if cond() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return cond()
    }

    // MARK: Helpers

    static func ms(_ s: Double) -> Double { (s * 10_000).rounded() / 10 }

    static func stats(_ xs: [Double]) -> [String: Double] {
        guard !xs.isEmpty else { return [:] }
        let s = xs.sorted()
        func p(_ q: Double) -> Double { s[min(s.count - 1, Int(q * Double(s.count)))] }
        return ["p50": p(0.5), "p95": p(0.95), "max": s.last ?? 0, "count": Double(s.count)]
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return (Double(info.phys_footprint) / 1_048_576 * 10).rounded() / 10
    }

    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6 + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
    }

    static var platform: String {
        #if os(iOS)
        return "iOS " + ProcessInfo.processInfo.operatingSystemVersionString
        #else
        return "macOS " + ProcessInfo.processInfo.operatingSystemVersionString
        #endif
    }

    static var buildKind: String {
        #if DEBUG
        return "Debug"
        #else
        return "Release"
        #endif
    }

    /// About 8 KB of Markdown: headings, lists, code blocks and a table, streamed by the replay agent.
    static let streamBody: String = {
        let block = """
        ## Streaming section

        The reply streams in small chunks, like a real provider at a high token rate. Each chunk grows the \
        same message, so only that row should change on screen while the rest of the thread stays still.

        - First point with `inline code` and **bold** text.
        - Second point with a [link](https://example.com).
          - A nested point.

        ```swift
        let rows = items.map { TimelineRow(item: $0) }
        for row in rows where row.isVisible { row.render() }
        ```

        | Step | Cost | Target |
        |:--|--:|--:|
        | Parse | 0.4 ms | 1 ms |
        | Layout | 1.1 ms | 2 ms |

        """
        return Array(repeating: block, count: 12).joined(separator: "\n")
    }()
}

// MARK: Frame recorder

/// Display link frame intervals (also used by the Mac Settings scroll bench, SettingsPerfProbe).
@MainActor
public final class FrameRecorder: NSObject {
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private(set) var intervals: [Double] = []
    private(set) var budget: Double = 1.0 / 60
    private var waiters: [CheckedContinuation<Double, Never>] = []

    public var refreshHz: Int { Int((1 / budget).rounded()) }

    public override init() { super.init() }

    public func start() {
        #if os(iOS)
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        #else
        guard let screen = NSScreen.main else { return }
        let l = screen.displayLink(target: self, selector: #selector(tick(_:)))
        #endif
        l.add(to: .main, forMode: .common)
        link = l
    }

    public func stop() { link?.invalidate(); link = nil }

    public func reset() { intervals.removeAll(); lastTimestamp = 0 }

    @objc private func tick(_ l: CADisplayLink) {
        let expected = l.targetTimestamp - l.timestamp
        if expected > 0.001 { budget = min(budget, expected) }
        var gap = 0.0
        if lastTimestamp > 0 {
            gap = l.timestamp - lastTimestamp
            intervals.append(gap)
        }
        lastTimestamp = l.timestamp
        let w = waiters
        waiters.removeAll()
        for c in w { c.resume(returning: gap) }
    }

    public func next() async { _ = await nextInterval() }

    public func nextInterval() async -> Double {
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Frame stats since the last reset. A hitch is a frame later than 1.5 budgets.
    public func summary() -> [String: Any] {
        let ms = intervals.map { $0 * 1000 }
        let budgetMs = budget * 1000
        let hitches = ms.filter { $0 > budgetMs * 1.5 }
        let total = ms.reduce(0, +)
        let hitchTime = hitches.map { $0 - budgetMs }.reduce(0, +)
        return [
            "frames": ms.count,
            "fps": total > 0 ? (Double(ms.count) / total * 1000 * 10).rounded() / 10 : 0,
            "frame_ms": ChatPerfProbe.stats(ms.map { ($0 * 10).rounded() / 10 }),
            "hitches": hitches.count,
            "hitches_over_16ms": ms.filter { $0 > 16.7 + budgetMs }.count,
            "hitch_ratio_ms_per_s": total > 0 ? (hitchTime / (total / 1000) * 10).rounded() / 10 : 0,
            "worst_frame_ms": ((ms.max() ?? 0) * 10).rounded() / 10,
        ]
    }
}

// MARK: Main run loop busy time

/// Time the main thread spends between waking up and going back to sleep, per run loop pass.
@MainActor
public final class RunLoopBusyRecorder {
    private var observer: CFRunLoopObserver?
    private var wokeAt: CFTimeInterval = 0
    private(set) var busy: [Double] = []
    private var started: CFTimeInterval = CACurrentMediaTime()

    var maxBusy: Double { busy.max() ?? 0 }

    public init() {}

    public func start() {
        let obs = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CACurrentMediaTime()
                if activity == .afterWaiting {
                    self.wokeAt = now
                } else if self.wokeAt > 0 {
                    self.busy.append(now - self.wokeAt)
                    self.wokeAt = 0
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
        observer = obs
    }

    public func stop() {
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
    }

    public func reset() { busy.removeAll(); started = CACurrentMediaTime() }

    public func summary() -> [String: Any] {
        let ms = busy.map { ($0 * 10_000).rounded() / 10 }
        let wall = CACurrentMediaTime() - started
        return [
            "passes": ms.count,
            "busy_ms": ChatPerfProbe.stats(ms),
            "passes_over_4ms": ms.filter { $0 > 4 }.count,
            "passes_over_16ms": ms.filter { $0 > 16 }.count,
            "utilization_percent": wall > 0 ? (busy.reduce(0, +) / wall * 1000).rounded() / 10 : 0,
        ]
    }
}

// MARK: Typing stand-in

/// Every 25 ms, a block is queued on the main queue as a key press would be; the delay before it runs
/// is the part of typing latency the chat adds while a reply streams.
@MainActor
private final class MainQueueLatency {
    private var timer: DispatchSourceTimer?
    private var delays: [Double] = []

    func start() {
        // A background queue fires the timer, so a busy main thread cannot delay the queueing itself.
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
        t.schedule(deadline: .now(), repeating: .milliseconds(25))
        t.setEventHandler(handler: Self.ping { [weak self] ms in self?.delays.append(ms) })
        t.resume()
        timer = t
    }

    func stop() { timer?.cancel(); timer = nil }

    /// Built outside the main actor: the timer fires on a background queue.
    nonisolated private static func ping(_ record: @escaping @MainActor (Double) -> Void) -> @Sendable () -> Void {
        {
            let queued = CACurrentMediaTime()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { record((CACurrentMediaTime() - queued) * 1000) }
            }
        }
    }

    func summary() -> [String: Double] { ChatPerfProbe.stats(delays.map { ($0 * 10).rounded() / 10 }) }
}

// MARK: Scroll driver

/// Moves the thread's scroll view directly, frame by frame, like a fast fling.
@MainActor
public final class ScrollDriver {
    #if os(iOS)
    private let view: UIScrollView
    init(_ v: UIScrollView) { view = v }

    static func timeline() -> ScrollDriver? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        var best: UIScrollView?
        func walk(_ v: UIView) {
            if let s = v as? UIScrollView, s.contentSize.height > (best?.contentSize.height ?? 0) { best = s }
            v.subviews.forEach(walk)
        }
        windows.forEach(walk)
        return best.map(ScrollDriver.init)
    }

    var contentHeight: CGFloat { view.contentSize.height }

    func toBottom() {
        let y = max(-view.adjustedContentInset.top, view.contentSize.height + view.adjustedContentInset.bottom - view.bounds.height)
        view.setContentOffset(CGPoint(x: 0, y: y), animated: false)
    }

    func scroll(by dy: CGFloat) -> CGFloat {
        let minY = -view.adjustedContentInset.top
        let maxY = max(minY, view.contentSize.height + view.adjustedContentInset.bottom - view.bounds.height)
        let old = view.contentOffset.y
        let y = min(maxY, max(minY, old + dy))
        view.setContentOffset(CGPoint(x: 0, y: y), animated: false)
        return y - old
    }
    #else
    private let view: NSScrollView
    public init(_ v: NSScrollView) { view = v }

    public static func timeline() -> ScrollDriver? {
        var best: NSScrollView?
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView, (s.documentView?.frame.height ?? 0) > (best?.documentView?.frame.height ?? 0) { best = s }
            v.subviews.forEach(walk)
        }
        for w in NSApp.windows where w.isVisible { if let c = w.contentView { walk(c) } }
        return best.map(ScrollDriver.init)
    }

    public var contentHeight: CGFloat { view.documentView?.frame.height ?? 0 }

    private var maxY: CGFloat { max(0, contentHeight - view.contentView.bounds.height) }

    public func toBottom() {
        let flipped = view.documentView?.isFlipped ?? true
        view.contentView.scroll(to: NSPoint(x: 0, y: flipped ? maxY : 0))
        view.reflectScrolledClipView(view.contentView)
    }

    public func scroll(by dy: CGFloat) -> CGFloat {
        let flipped = view.documentView?.isFlipped ?? true
        let d = flipped ? dy : -dy
        let old = view.contentView.bounds.origin.y
        let y = min(maxY, max(0, old + d))
        view.contentView.scroll(to: NSPoint(x: 0, y: y))
        view.reflectScrolledClipView(view.contentView)
        return flipped ? y - old : old - y
    }
    #endif
}
