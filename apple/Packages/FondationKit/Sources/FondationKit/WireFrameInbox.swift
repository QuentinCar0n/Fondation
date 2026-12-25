import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// Audit PERF3: the live stream's frames are parsed off the main actor, streaming deltas are
// applied in batches at most every `WireFrameCoalescer.interval`, and the shell cache is written
// to disk by a background writer, latest snapshot wins.

/// One WebSocket frame parsed off the main actor: the JSON object, plus the typed values that
/// were costly to decode on the main thread (the shell snapshot, a terminal snapshot).
///
/// `@unchecked Sendable`: `payload` comes from `JSONSerialization` (immutable Foundation
/// containers) and is never mutated after `decode`.
struct DecodedWireFrame: @unchecked Sendable {
    /// `payload.frame`: `shell`, `event_delta`, `stream_append`...
    let type: String
    let payload: [String: Any]
    /// `event.type` of an `event_delta` frame.
    let eventType: String?
    /// The decoded snapshot of a `shell` frame (nil when it did not decode).
    let shell: ShellSnapshot?
    /// The decoded snapshot of a `terminal_snapshot_data` frame.
    let terminalSnapshot: TerminalSnapshot?
    /// Whether the parse ran on the main thread (diagnostics and tests).
    let decodedOnMainThread: Bool

    var event: [String: Any]? { payload["event"] as? [String: Any] }

    /// Streaming deltas: frames a turn or a terminal sends many times a second. They are applied
    /// in batches; every other frame applies at once, after the pending deltas.
    var isStreamingDelta: Bool {
        switch type {
        case "stream_append", "command_output_chunk", "terminal_grid_diff": return true
        case "event_delta": return eventType == "turn_item_upserted"
        default: return false
        }
    }

    /// The item of a streamed `turn_item_upserted` snapshot (still streaming), else nil. A newer
    /// snapshot of the same item replaces it within a batch.
    var supersedableItemId: String? {
        guard type == "event_delta", eventType == "turn_item_upserted", let ev = event,
              let kind = ev["kind"] as? [String: Any], kind["streaming"] as? Bool == true else { return nil }
        return ev["id"] as? String
    }

    /// Parses a frame. Pure and nonisolated: call it through `decodeOffMain` from the main actor.
    nonisolated static func decode(_ data: Data) -> DecodedWireFrame? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = obj["payload"] as? [String: Any],
              let type = payload["frame"] as? String else { return nil }
        let eventType = (payload["event"] as? [String: Any])?["type"] as? String
        var shell: ShellSnapshot?
        var terminal: TerminalSnapshot?
        switch type {
        case "shell":
            shell = Self.decodeNested(payload["snapshot"], as: ShellSnapshot.self)
        case "terminal_snapshot_data":
            terminal = Self.decodeNested(payload["snapshot"], as: TerminalSnapshot.self)
        default:
            break
        }
        return DecodedWireFrame(type: type, payload: payload, eventType: eventType, shell: shell,
                                terminalSnapshot: terminal, decodedOnMainThread: Thread.isMainThread)
    }

    /// `decode` on a background thread; the caller resumes on its own actor with the result, so
    /// frames awaited one after the other keep their order.
    nonisolated static func decodeOffMain(_ data: Data) async -> DecodedWireFrame? {
        await Task.detached(priority: .userInitiated) { decode(data) }.value
    }

    private nonisolated static func decodeNested<T: Decodable>(_ obj: Any?, as: T.Type) -> T? {
        guard let obj, JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

/// Holds streaming deltas between two applications: the first delta after a quiet moment
/// applies at once, later ones wait for the next slot, at most one application per `interval`.
/// Order is kept: `take()` returns the deltas in arrival order, and the store calls it before it
/// applies any other frame.
@MainActor
final class WireFrameCoalescer {
    /// About one display frame at 60 Hz.
    static let interval: Duration = .milliseconds(16)

    private(set) var pending: [DecodedWireFrame] = []
    /// Batches applied so far (tests).
    private(set) var flushCount = 0
    private var lastFlush: ContinuousClock.Instant?
    private var flushTask: Task<Void, Never>?
    private let clock = ContinuousClock()

    /// Queues `frame`; `apply` receives the batch, now when the last batch is older than
    /// `interval`, else at the next slot.
    func enqueue(_ frame: DecodedWireFrame, apply: @escaping @MainActor ([DecodedWireFrame]) -> Void) {
        pending.append(frame)
        guard flushTask == nil else { return }
        let now = clock.now
        let wait = lastFlush.map { Self.interval - (now - $0) } ?? .zero
        if wait <= .zero {
            apply(take())
            return
        }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            self.flushTask = nil
            apply(self.take())
        }
    }

    /// The pending deltas, oldest first, with superseded streaming snapshots dropped. Cancels
    /// the scheduled application.
    func take() -> [DecodedWireFrame] {
        flushTask?.cancel()
        flushTask = nil
        guard !pending.isEmpty else { return [] }
        let batch = Self.collapse(pending)
        pending.removeAll(keepingCapacity: true)
        lastFlush = clock.now
        flushCount += 1
        return batch
    }

    /// Drops the pending deltas unapplied (the stream they came from was replaced).
    func discard() {
        flushTask?.cancel()
        flushTask = nil
        pending.removeAll()
    }

    /// A streaming snapshot followed right away by a newer snapshot of the same item is dropped:
    /// the newer one carries all of its text. Anything else in between keeps both.
    nonisolated static func collapse(_ frames: [DecodedWireFrame]) -> [DecodedWireFrame] {
        var out: [DecodedWireFrame] = []
        out.reserveCapacity(frames.count)
        for f in frames {
            if let last = out.last, let id = last.supersedableItemId,
               f.type == "event_delta", f.eventType == "turn_item_upserted", f.event?["id"] as? String == id {
                out.removeLast()
            }
            out.append(f)
        }
        return out
    }
}

/// Writes the shell cache off the main thread. Writes to one file are throttled: the first
/// request starts a `delay`, requests meanwhile replace its content, then one write lands.
actor ShellCacheWriter {
    static let shared = ShellCacheWriter()
    static let delay: Duration = .milliseconds(500)

    private var pending: [URL: @Sendable () -> Data?] = [:]
    private var timers: [URL: Task<Void, Never>] = [:]
    /// Files written so far (tests).
    private(set) var writes = 0

    /// Schedules a write of `encode()` to `url`; `encode` runs here, not on the caller's actor.
    func schedule(_ url: URL, delay: Duration = ShellCacheWriter.delay, encode: @escaping @Sendable () -> Data?) {
        pending[url] = encode
        guard timers[url] == nil else { return }
        timers[url] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.flush(url)
        }
    }

    /// Writes what is pending for `url` now.
    func flush(_ url: URL) {
        timers.removeValue(forKey: url)?.cancel()
        guard let encode = pending.removeValue(forKey: url), let data = encode() else { return }
        try? data.write(to: url, options: ThreadPageCache.writeOptions)
        writes += 1
    }

    /// Writes everything pending now (app going to the background, tests).
    func flushAll() {
        for url in Array(pending.keys) { flush(url) }
    }

    /// Observers that write the pending cache when the app leaves (iOS: background, with a
    /// background task so the write finishes; Mac: quit). Without them the last snapshot of the
    /// debounce window was lost when iOS suspended the app.
    @MainActor static func observeAppExit() -> [NSObjectProtocol] {
        let nc = NotificationCenter.default
        #if canImport(UIKit) && !os(watchOS)
        let names = [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification]
        #elseif canImport(AppKit)
        let names = [NSApplication.willTerminateNotification]
        #else
        let names: [Notification.Name] = []
        #endif
        return names.map { name in
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { flushPendingInBackground() }
            }
        }
    }

    @MainActor private static func flushPendingInBackground() {
        #if canImport(UIKit) && !os(watchOS)
        var bg = UIBackgroundTaskIdentifier.invalid
        bg = UIApplication.shared.beginBackgroundTask(withName: "shell-cache") {
            UIApplication.shared.endBackgroundTask(bg)
        }
        Task {
            await ShellCacheWriter.shared.flushAll()
            UIApplication.shared.endBackgroundTask(bg)
        }
        #else
        Task { await ShellCacheWriter.shared.flushAll() }
        #endif
    }
}

/// The live stream's entry point (PERF3): frames arrive here parsed, streaming deltas are batched.
@MainActor
extension FondationStoreViewModel {
    /// One frame, parsed and applied at once (tests and callers outside the live stream).
    func handleWireFrameJSON(_ raw: String) async {
        guard let frame = DecodedWireFrame.decode(Data(raw.utf8)) else { return }
        await acceptWireFrame(frame, coalesce: false)
    }

    /// A streaming delta joins the next batch; any other frame applies after the pending deltas.
    func acceptWireFrame(_ frame: DecodedWireFrame, coalesce: Bool = true) async {
        defer { MainChatCenter.shared.received(frame, from: self) } // #28
        if frame.isStreamingDelta && coalesce {
            frameCoalescer.enqueue(frame) { [weak self] batch in batch.forEach { self?.applyStreamingDelta($0) } }
            return
        }
        flushWireDeltas()
        if frame.isStreamingDelta { applyStreamingDelta(frame) } else { await applyWireFrame(frame) }
    }

    /// Applies the pending streaming deltas now, in arrival order.
    func flushWireDeltas() {
        for f in frameCoalescer.take() { applyStreamingDelta(f) }
    }

    /// `terminal_grid_diff`: rewrites the dirty rows of one terminal.
    func applyTerminalGridDiff(_ payload: [String: Any]) {
        guard let termId = payload["terminal_id"] as? String,
              let cols = payload["cols"] as? Int,
              let rows = payload["rows"] as? Int,
              let dirty = payload["dirty_rows"] as? [[String: Any]],
              // A malformed frame is dropped: UInt16(_) and Array(repeating:count:) trap
              // out of range. The daemon bounds terminals to 1000x500.
              (1...1000).contains(cols), (1...500).contains(rows) else { return }
        let curRow = UInt16(clamping: payload["cursor_row"] as? Int ?? 0)
        let curCol = UInt16(clamping: payload["cursor_col"] as? Int ?? 0)
        var snap = terminalSnapshots[termId] ?? TerminalSnapshot(
            terminalId: termId,
            cols: UInt16(cols),
            rows: UInt16(rows),
            cursorRow: curRow,
            cursorCol: curCol,
            lines: Array(repeating: "", count: rows)
        )
        if snap.lines.count != rows {
            snap.lines = Array(repeating: "", count: rows)
        }
        for rowObj in dirty {
            if let idx = rowObj["row"] as? Int, let txt = rowObj["text"] as? String, snap.lines.indices.contains(idx) {
                snap.lines[idx] = txt
            }
        }
        terminalSnapshots[termId] = TerminalSnapshot(
            terminalId: termId,
            cols: UInt16(cols),
            rows: UInt16(rows),
            cursorRow: curRow,
            cursorCol: curCol,
            lines: snap.lines
        )
    }
}
