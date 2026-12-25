import FondationKit
import Foundation
import SwiftUI

/// Perf (design/perf/chat-perf-2026-12-15.md): the thread view's body runs on every store change, and
/// `TimelineBlock.build` walks every loaded item. The last result is kept while the items and the working
/// run are the same (`==` on the same array storage is a pointer check), so a change that does not touch
/// the timeline costs nothing here.
@MainActor
enum TimelineBlockCache {
    private static var items: [TurnItem] = []
    private static var workingRunId: String?
    /// How the running turn's steps show: fold, hidden or opened from the working row (Simple mode).
    private static var runningWork = TimelineRunningWork.fold
    /// Settings > Chat > "Tool calls in chat" of the last build.
    private static var toolCalls = ToolCallsInChat.showAll
    private static var blocks: [TimelineBlock] = []
    /// The turn that ran last: its end comes a frame before its checkpoint (`TimelinePlanRows.split`).
    private static var ranLast: String?

    /// [bots] Replies a bot wrote on its own, from the last build (BotProactiveTimeline).
    static private(set) var proactiveIds: Set<String> = []

    static func blocks(_ items: [TurnItem], workingRunId: String?) -> [TimelineBlock] {
        if let workingRunId { ranLast = workingRunId }
        let running = TimelineRunningWork.current(runId: workingRunId)
        let mode = ToolCallsInChat(stored: UserDefaults.standard.string(forKey: Pref.toolCallsInChat))
        if workingRunId == Self.workingRunId, running == runningWork, mode == toolCalls, items == Self.items, !ChatPerfFlags.legacy { return blocks }
        // A bot's heartbeat invites and quiet checks are folded away (BotProactiveTimeline), then the
        // tool calls the setting hides leave (TimelineToolCallFilter, FondationKit).
        let folded = BotProactiveTimeline.fold(TimelineToolCallFilter.visible(items, mode: mode, workingRunId: workingRunId))
        proactiveIds = folded.proactiveIds
        if ChatPerfFlags.legacy { return TimelineBlock.build(folded.items, workingRunId: workingRunId, runningWork: running) }
        let built = TimelineBlock.build(folded.items, workingRunId: workingRunId, runningWork: running,
                                        endedRunId: workingRunId == nil ? ranLast : nil)
        Self.items = items
        Self.workingRunId = workingRunId
        Self.runningWork = running
        Self.toolCalls = mode
        Self.blocks = built
        info = nil
        return built
    }

    private static var info: TimelineRowInfo?

    /// Row data of the last build for the AppKit timeline (TimelineAppKit.swift), made once per build.
    static func rowInfo(_ items: [TurnItem], workingRunId: String?) -> TimelineRowInfo {
        let b = blocks(items, workingRunId: workingRunId)
        if let info, !ChatPerfFlags.legacy { return info }
        let made = TimelineRowInfo(blocks: b, items: items)
        info = made
        return made
    }
}

/// Per-block data of one build: ids (one array, so an unchanged timeline compares by pointer), first item
/// ordinals, content versions and previous-item ordinals (both computed on demand and kept).
@MainActor
final class TimelineRowInfo {
    let blocks: [TimelineBlock]
    let ids: [String]
    private let items: [TurnItem]
    private var versions: [Int?]
    private var itemIndex: [String: Int]?

    init(blocks: [TimelineBlock], items: [TurnItem]) {
        self.blocks = blocks
        self.items = items
        ids = blocks.map(\.id)
        versions = Array(repeating: nil, count: blocks.count)
    }

    func firstOrdinal(_ b: Int) -> UInt64? { blocks[b].firstItem?.ordinal }

    func version(_ b: Int) -> Int {
        if let v = versions[b] { return v }
        var h = Hasher()
        switch blocks[b] {
        case .item(let it):
            h.combine(it.id)
            h.combine(it.updatedAtMs)
        case .artifacts(let its):
            for it in its {
                h.combine(it.id)
                h.combine(it.updatedAtMs)
            }
        case .work(_, let its, let dur, let running):
            for it in its {
                h.combine(it.id)
                h.combine(it.updatedAtMs)
            }
            h.combine(dur / 1000)
            h.combine(running)
        }
        let v = h.finalize()
        versions[b] = v
        return v
    }

    /// Ordinal of the item just before the block's first item in the page (skipped turns, moved thread).
    func previousOrdinal(_ b: Int) -> UInt64? {
        guard let first = blocks[b].firstItem else { return nil }
        if itemIndex == nil {
            var map: [String: Int] = [:]
            map.reserveCapacity(items.count)
            for (i, it) in items.enumerated() { map[it.id] = i }
            itemIndex = map
        }
        guard let i = itemIndex?[first.id], i > 0 else { return nil }
        return items[i - 1].ordinal
    }
}

extension TimelineBlockCache {
    /// The blocks of the last build, for jumps that start outside the view body.
    static var last: [TimelineBlock] { blocks }
}

/// Perf (design/perf/chat-perf-2026-12-15.md): a lazy stack anchored at its end measures every row above
/// the visible ones, so opening a thread or laying out a frame cost grew with the whole loaded thread.
/// Only the newest `initial` blocks are in the stack when a thread opens; `step` more join each time the
/// reader nears the top, and a jump (minimap, find, banner) first adds the rows down from its target.
@MainActor @Observable
final class TimelineTailWindow {
    static let shared = TimelineTailWindow()
    /// Blocks in the stack when a thread opens (a block can be a long reply: a screen or more).
    static let initial = 8
    /// Blocks added each time the reader nears the top.
    static let step = 12
    private var threadId: String?
    /// Follows the end of the thread on screen, until the reader scrolls up.
    @ObservationIgnored let follower = TimelineFollower()
    /// First block shown. Nil, or another thread: the newest `initial` blocks, so the window follows new rows.
    private var firstId: String?

    func visible(_ blocks: [TimelineBlock], threadId: String) -> ArraySlice<TimelineBlock> {
        if ChatPerfFlags.legacy { return blocks[...] }
        return blocks[start(blocks, threadId: threadId)...]
    }

    func hidesEarlier(_ blocks: [TimelineBlock], threadId: String) -> Bool {
        !ChatPerfFlags.legacy && start(blocks, threadId: threadId) > 0
    }

    /// One more step of rows. False when all of them are shown.
    @discardableResult
    func showMore(_ blocks: [TimelineBlock], threadId: String) -> Bool {
        let s = start(blocks, threadId: threadId)
        guard s > 0 else { return false }
        self.threadId = threadId
        firstId = blocks[max(0, s - Self.step)].id
        return true
    }

    /// The reader left the end: the window stops sliding, so blocks that arrive at the end do not take
    /// rows out above the reader (with the newest-`initial` window, each new block dropped the oldest one
    /// and moved what was on screen).
    func hold(_ blocks: [TimelineBlock], threadId: String) {
        guard !ChatPerfFlags.legacy, threadId != self.threadId || firstId == nil else { return }
        let s = start(blocks, threadId: threadId)
        guard blocks.indices.contains(s) else { return }
        self.threadId = threadId
        firstId = blocks[s].id
    }

    /// Adds the block holding `id` and every block below it. True when rows were added.
    @discardableResult
    func reveal(_ id: String, in blocks: [TimelineBlock], threadId: String) -> Bool {
        let s = start(blocks, threadId: threadId)
        guard s > 0, let i = blocks.firstIndex(where: { $0.holds(id) }), i < s else { return false }
        self.threadId = threadId
        firstId = blocks[i].id
        return true
    }

    /// `scrollTo` a row, after adding it to the stack when it was outside the window.
    func scroll(_ proxy: ScrollViewProxy, to id: String, anchor: UnitPoint?, threadId: String?, animation: Animation? = nil) {
        let go = {
            self.follower.jump()
            if let animation { withAnimation(animation) { proxy.scrollTo(id, anchor: anchor) } } else { proxy.scrollTo(id, anchor: anchor) }
        }
        if let threadId, reveal(id, in: TimelineBlockCache.last, threadId: threadId) {
            DispatchQueue.main.async(execute: go) // the row exists from the next update on
        } else {
            go()
        }
    }

    private func start(_ blocks: [TimelineBlock], threadId: String) -> Int {
        let tail = max(0, blocks.count - Self.initial)
        guard threadId == self.threadId, let firstId, let i = blocks.firstIndex(where: { $0.id == firstId }) else { return tail }
        return min(i, tail)
    }
}

extension TimelineBlock {
    var firstItem: TurnItem? {
        switch self {
        case .item(let item): return item
        case .work(_, let items, _, _), .artifacts(let items): return items.first
        }
    }

    func holds(_ id: String) -> Bool {
        switch self {
        case .item(let item): return item.id == id
        case .artifacts(let items): return items.contains { $0.id == id }
        case .work(_, let items, _, _): return self.id == id || items.contains { $0.id == id }
        }
    }
}

/// Follow-the-end of the SwiftUI timeline (default path): `TimelineFollower`, FondationKit.
///
/// Before, the scroll view's bottom size anchor was always on. With a reply streaming, a reader who
/// scrolled up got a blank timeline with "Scroll to end", "Scroll to end" did not stay at the end, and
/// a message sent from higher up did not bring the view to the reply (design/perf/chat-perf-2026-12-15.md,
/// "Follow the end"). Switching that anchor with the follow state does not work: the new anchor applies
/// one layout pass late, and a height correction in that pass pins the view to the end again. So content
/// size changes keep the offset (top anchor) and, while following, growth puts the view back at the end
/// (a `scrollTo` of the last row, which is already laid out).
struct TimelineFollowing: ViewModifier {
    let threadId: String?
    let proxy: ScrollViewProxy

    @ViewBuilder func body(content: Content) -> some View {
        if ChatPerfFlags.legacy { content } else {
            content.followsTimelineEnd(TimelineTailWindow.shared.follower, threadId: threadId, scrollToEnd: { proxy.scrollTo("bottom", anchor: .bottom) }, left: {
                if let threadId { TimelineTailWindow.shared.hold(TimelineBlockCache.last, threadId: threadId) }
            }, earlier: {
                guard let threadId else { return false }
                return TimelineTailWindow.shared.showMore(TimelineBlockCache.last, threadId: threadId)
            })
        }
    }
}

extension View {
    /// What the reader looks at stays in place while rows above it change (TimelineReaderPosition, FondationKit).
    @ViewBuilder func timelineKeepsReaderPosition(threadId: String?) -> some View {
        if ChatPerfFlags.legacy { self } else { keepsReaderPosition(threadId: threadId) }
    }
}
