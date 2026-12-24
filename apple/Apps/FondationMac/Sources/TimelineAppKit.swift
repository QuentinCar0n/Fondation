import AppKit
import FondationKit
import os
import SwiftUI

// Mac thread timeline in AppKit (design/perf/chat-perf-2026-12-15.md, "Mac timeline in AppKit").
//
// Same design as the iPhone (`MobileTimelineCollection`):
// - One persistent SwiftUI view per row (`NSHostingView`), kept by row id across updates and across
//   threads: a row back on screen is neither rebuilt nor measured again, its state (@State, "Worked for"
//   fold) survives. Views of rows far away are recycled through a small pool.
// - A hand-made vertical stack in an `NSScrollView`: heights cached by row id, column width and content
//   version, no auto layout. Views are mounted a screen and a half before they show and unmounted only
//   past `maxMounted`.
// - Opening a thread measures only its last screen and a half and lands on its end: no pass over the rows
//   above (the SwiftUI `LazyVStack` anchored at its end measured every row above the visible ones).
// - A row reports its own height when it changes (fold, image loaded, streamed text). A row above the
//   viewport that changes height moves the content by the same amount: nothing on screen jumps.
// - Pinned to the end while new rows or streamed text arrive, unless the reader scrolled up.
// - Idle prewarm: rows around the viewport are measured and mounted in slices of a few milliseconds.
//
// Opt-in: `FONDATION_TIMELINE=appkit`. The default stays the SwiftUI timeline with the tail window
// (TimelinePerf.swift); `FONDATION_PERF_LEGACY=1` gives the original SwiftUI timeline. This path opens and
// switches threads about 2.5x faster, but flings slower and holds more memory than the SwiftUI one with
// today's Markdown rows (design/perf/chat-perf-2026-12-15.md, "Mac timeline in AppKit").

enum MacTimelineMode {
    static let appKit: Bool = {
        if ChatPerfFlags.legacy { return false }
        return ProcessInfo.processInfo.environment["FONDATION_TIMELINE"] == "appkit"
    }()
}

/// Data a block row shows: while it is equal, the row keeps its view.
struct MacTimelineToken: Equatable {
    var items: [TurnItem] = []
    var outputs: [String?] = []
    var running = false
    var durationMs: Int64 = 0
    /// Latest reply of the thread (its action bar stays visible).
    var latest = false
    /// Ordinal of the item before the block (skipped turns and moved-thread dividers above it).
    var previousOrdinal: UInt64?
}

/// A fixed row (header, footers, buttons): few of them. With a `key`, the view is renewed only when the
/// key (or the context) changes: streamed text then updates the streaming row alone, not every footer.
/// Without one, renewed on every update.
struct MacTimelineFixedRow {
    let id: String
    var key: AnyHashable? = nil
    let content: () -> AnyView
}

/// Rows of the timeline: fixed rows above, one row per block, fixed rows below. Block rows are only an
/// index: their view and token come from shared functions (no closure per row: a long thread has thousands).
struct MacTimelineRows {
    var threadId: String?
    var head: [MacTimelineFixedRow] = []
    var blockIds: [String] = []
    var tail: [MacTimelineFixedRow] = []
    var content: (Int) -> AnyView = { _ in AnyView(EmptyView()) }
    var token: (Int) -> MacTimelineToken = { _ in MacTimelineToken() }
    /// Ordinal of a block's first item (scroll memory).
    var ordinal: (Int) -> UInt64? = { _ in nil }
    /// Content version of a block for the height cache (items and their updates, run state): a row measured
    /// with another version is measured again. Cheap: read from a cache, called for every row on a relayout.
    var version: (Int) -> Int = { _ in 0 }
    /// Changes with what every row reads from its environment (color scheme, run state, checkpoints,
    /// machines): every row view is renewed.
    var contextKey: Int = 0
    /// The message column: left edge and width, like the composer below it.
    var columnLeft: CGFloat = 0
    var columnWidth: CGFloat = 0
}

enum MacTimelineAnchor { case top, center }

/// Jumps into the AppKit timeline from outside it (minimap, find, banners, read aloud, "Scroll to end"),
/// and the "far from the end" state of the "Scroll to end" button.
@MainActor @Observable
final class MacTimelineController {
    var farFromEnd = false
    @ObservationIgnored fileprivate weak var coordinator: MacTimelineCollection.Coordinator?

    func scroll(to id: String, anchor: MacTimelineAnchor, animated: Bool) {
        coordinator?.scroll(to: id, anchor: anchor, animated: animated)
    }

    func scrollToEnd(animated: Bool) {
        coordinator?.scrollToEnd(animated: animated)
    }
}

/// Scroll position to restore once, when the thread that was open before a crash reopens.
@MainActor
enum MacTimelineRestore {
    private static var pending: (threadId: String, position: ThreadScrollMemory.Position)?

    static func arm(_ place: LaunchSession.Place?) {
        guard MacTimelineMode.appKit else { return }
        pending = ThreadScrollMemory.shared.restoreTarget(after: place)
    }

    static func take(_ threadId: String) -> ThreadScrollMemory.Position? {
        guard let p = pending, p.threadId == threadId else { return nil }
        pending = nil
        return p.position
    }
}

private let timelineSignposter = OSSignposter(subsystem: "com.ultra.fondation.mac", category: "timeline")

struct MacTimelineCollection: NSViewRepresentable {
    let model: MacTimelineRows
    let controller: MacTimelineController
    let minimap: TimelineMinimapState
    /// Floating composer and banners over the bottom of the timeline: the last row stays above them.
    let bottomInset: CGFloat
    /// Loads the page around an item (scroll restore of a row older than the first page).
    var loadAround: (String, UInt64) -> Void = { _, _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MacTimelineScrollView {
        let sv = MacTimelineScrollView()
        sv.drawsBackground = false
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = false
        sv.autohidesScrollers = true
        sv.scrollerStyle = .overlay
        sv.verticalScrollElasticity = .allowed
        sv.horizontalScrollElasticity = .none
        sv.automaticallyAdjustsContentInsets = false
        sv.contentInsets = NSEdgeInsetsZero
        sv.contentView.drawsBackground = false
        sv.contentView.postsBoundsChangedNotifications = true
        let doc = MacTimelineDocumentView()
        doc.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
        sv.documentView = doc
        context.coordinator.attach(sv)
        controller.coordinator = context.coordinator
        return sv
    }

    func updateNSView(_ sv: MacTimelineScrollView, context: Context) {
        let c = context.coordinator
        controller.coordinator = c
        c.controller = controller
        c.minimap = minimap
        c.loadAround = loadAround
        c.setBottomInset(bottomInset)
        c.apply(model)
    }

    /// Takes the space offered. Without it SwiftUI asks the scroll view for its `fittingSize` on every layout
    /// of the window, which loads the constraints of every mounted row (and of their text views) into a
    /// temporary Auto Layout engine: a third of the main thread while scrolling or streaming.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MacTimelineScrollView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 400, height: proposal.height ?? 400)
    }

    static func dismantleNSView(_ sv: MacTimelineScrollView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    @MainActor
    final class Coordinator: NSObject {
        private weak var scroll: MacTimelineScrollView?
        weak var controller: MacTimelineController?
        weak var minimap: TimelineMinimapState?
        var loadAround: (String, UInt64) -> Void = { _, _ in }

        // Rows
        private var threadId: String?
        private var head: [MacTimelineFixedRow] = []
        private var tail: [MacTimelineFixedRow] = []
        private var blockIds: [String] = []
        private(set) var ids: [String] = []
        private var index: [String: Int] = [:]
        private var blockContent: (Int) -> AnyView = { _ in AnyView(EmptyView()) }
        private var blockToken: (Int) -> MacTimelineToken = { _ in MacTimelineToken() }
        private var blockOrdinal: (Int) -> UInt64? = { _ in nil }
        private var blockVersion: (Int) -> Int = { _ in 0 }
        /// Inside `apply` (a SwiftUI update): observed state written from here waits for the next turn.
        private var inApply = false
        private var contextKey = 0
        private var columnLeft: CGFloat = 0
        private var columnWidth: CGFloat = 0

        // Views
        private var hosts: [String: MacTimelineHost] = [:]
        private var mounted: Set<String> = []
        private var pool: [MacTimelineRowBox] = []
        private let heights = MacTimelineHeights()

        // Stack
        private var ys: [CGFloat] = []
        private var hs: [CGFloat] = []
        private var total: CGFloat = 0
        private var measuredSum: CGFloat = 0
        private var measuredCount: CGFloat = 0

        // Scroll state
        private var pendingEnd = true
        private var adjusting = false
        private var liveScrolling = false
        private var lastScrollTime: CFTimeInterval = 0
        private var far = false
        private var stuckToEnd = true
        private var lastViewportHeight: CGFloat = 0
        private var floatingInset: CGFloat = 0
        private var scrollTarget: (id: String, anchor: MacTimelineAnchor)?
        private var prewarmScheduled = false
        private var pendingOffsetDelta: CGFloat = 0
        private var restore: ThreadScrollMemory.Position?
        private var restoreDeadline: CFTimeInterval = 0
        private var restoreLoadAsked = false
        private var saveScheduled = false
        private var minimapRange: Range<Int> = 0..<0
        private var minimapScheduled = false
        private var pendingReports: [String: CGFloat] = [:]
        private var reportScheduled = false
        private var observers: [NSObjectProtocol] = []

        static let estimate: CGFloat = 160
        let spacing: CGFloat = ReadingMetrics.timelineGap
        let top: CGFloat = 16
        /// Live row views at most (mounted near the viewport, plus those kept from a recent measure or another
        /// thread). Past it, the farthest are recycled.
        private let maxHosts = 180
        private let maxPool = 24
        static let maxMounted = 120
        static let prewarmRows = 60

        func attach(_ sv: MacTimelineScrollView) {
            scroll = sv
            sv.onLayout = { [weak self] in self?.scrollWillLayout() }
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: NSView.boundsDidChangeNotification, object: sv.contentView, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.didScroll() }
            })
            observers.append(nc.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: sv, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.liveScrolling = true }
            })
            observers.append(nc.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: sv, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.liveScrolling = false
                    self?.schedulePrewarm(after: 0.15)
                }
            })
        }

        func teardown() {
            for o in observers { NotificationCenter.default.removeObserver(o) }
            observers.removeAll()
            for id in Array(hosts.keys) { dropHost(id) }
            pool.removeAll()
        }

        // MARK: Geometry

        private var doc: MacTimelineDocumentView? { scroll?.documentView as? MacTimelineDocumentView }
        private var clip: NSClipView? { scroll?.contentView }
        private var offsetY: CGFloat { clip?.bounds.origin.y ?? 0 }
        private var viewportHeight: CGFloat { clip?.bounds.height ?? 0 }
        private var ready: Bool { (scroll?.bounds.width ?? 0) > 0 && columnWidth > 0 }
        private var bottomPad: CGFloat { spacing + max(1, floatingInset + 12) + 16 }

        private func distanceToEnd() -> CGFloat { total - (offsetY + viewportHeight) }
        private func endOffset() -> CGFloat { max(0, total - viewportHeight) }

        private func setOffset(_ y: CGFloat) {
            guard let sv = scroll else { return }
            let was = adjusting
            adjusting = true
            sv.contentView.setBoundsOrigin(NSPoint(x: 0, y: y))
            sv.reflectScrolledClipView(sv.contentView)
            adjusting = was
            updateFar()
            // Jumps (minimap, find, banners) move the view too: remembered like a scroll by hand.
            if !pendingEnd { scheduleSave() }
        }

        /// "Scroll to end" shows once the reader is more than 60 pt above the end (as before).
        private func updateFar() {
            let isFar = !pendingEnd && distanceToEnd() > 60
            guard isFar != far else { return }
            far = isFar
            if inApply {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let c = self.controller, c.farFromEnd != self.far else { return }
                    c.farFromEnd = self.far
                }
            } else if controller?.farFromEnd != isFar {
                controller?.farFromEnd = isFar
            }
        }

        private func updateDocumentSize() {
            guard let sv = scroll, let doc else { return }
            let size = NSSize(width: sv.contentView.bounds.width, height: max(total, viewportHeight))
            if abs(doc.frame.width - size.width) > 0.25 || abs(doc.frame.height - size.height) > 0.25 {
                let was = adjusting
                adjusting = true
                doc.setFrameSize(size)
                adjusting = was
            }
        }

        func setBottomInset(_ raw: CGFloat) {
            guard abs(raw - floatingInset) > 0.5 else { return }
            let atEnd = pendingEnd || distanceToEnd() < 2
            floatingInset = raw
            scroll?.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: raw, right: 0)
            guard !ids.isEmpty, ys.count == ids.count else { return }
            fixTotal()
            updateDocumentSize()
            if atEnd && !liveScrolling && !pendingEnd { setOffset(endOffset()) }
            if !pendingEnd { updateMounted() }
        }

        // MARK: Data

        private func spec(_ i: Int) -> (fixed: MacTimelineFixedRow?, block: Int) {
            if i < head.count { return (head[i], -1) }
            let b = i - head.count
            if b < blockIds.count { return (nil, b) }
            return (tail[b - blockIds.count], -1)
        }

        private func content(_ i: Int) -> AnyView {
            let s = spec(i)
            return s.fixed?.content() ?? blockContent(s.block)
        }

        private func token(_ i: Int) -> MacTimelineToken? {
            let s = spec(i)
            return s.fixed == nil ? blockToken(s.block) : nil
        }

        private func isBlock(_ i: Int) -> Bool { i >= head.count && i < head.count + blockIds.count }

        private func version(_ i: Int) -> Int {
            isBlock(i) ? blockVersion(i - head.count) : 0
        }

        func apply(_ model: MacTimelineRows) {
            guard let sv = scroll else { return }
            let preAnchor = currentAnchor()
            let threadChanged = model.threadId != threadId
            let widthChanged = abs(model.columnWidth - columnWidth) > 0.5 || abs(model.columnLeft - columnLeft) > 0.5
            let contextChanged = model.contextKey != contextKey
            blockContent = model.content
            blockToken = model.token
            blockOrdinal = model.ordinal
            blockVersion = model.version
            inApply = true
            defer { inApply = false }
            contextKey = model.contextKey
            columnLeft = model.columnLeft
            columnWidth = model.columnWidth

            let oldIds = ids
            let sameIds = model.blockIds == blockIds && model.head.map(\.id) == head.map(\.id) && model.tail.map(\.id) == tail.map(\.id)
            head = model.head
            tail = model.tail
            if !sameIds {
                blockIds = model.blockIds
                var list: [String] = []
                list.reserveCapacity(head.count + blockIds.count + tail.count)
                list.append(contentsOf: head.map(\.id))
                list.append(contentsOf: blockIds)
                list.append(contentsOf: tail.map(\.id))
                // A duplicate id keeps its first row (a fixed row never shares a block id in practice).
                var seen = Set<String>()
                var map: [String: Int] = [:]
                map.reserveCapacity(list.count)
                for (i, id) in list.enumerated() where seen.insert(id).inserted { map[id] = i }
                ids = list
                index = map
            }

            if threadChanged {
                threadId = model.threadId
                pendingEnd = true
                restore = model.threadId.flatMap { MacTimelineRestore.take($0) }
                restoreDeadline = CACurrentMediaTime() + 10
                restoreLoadAsked = false
                for id in mounted { hosts[id]?.box.removeFromSuperview() }
                mounted.removeAll()
                minimapRange = 0..<0
            }

            var changed = !sameIds
            // Only rows whose data changed get a new view; fixed rows every time.
            for (id, host) in hosts {
                guard let i = index[id] else { continue }
                let t = token(i)
                let fixedKey = spec(i).fixed?.key
                let dataChanged = t != nil && t != host.token
                let fixedStale = t == nil && (fixedKey == nil || fixedKey != host.fixedKey)
                if fixedStale || dataChanged || contextChanged || widthChanged || host.context != contextKey {
                    host.token = t
                    host.fixedKey = fixedKey
                    host.context = contextKey
                    host.view.rootView = hosted(id: id, i)
                    if dataChanged, !mounted.contains(id) {
                        heights.forget([id]) // block data changed off screen: measured again before it shows
                        changed = true
                    }
                }
            }
            if widthChanged || contextChanged { changed = true }

            if !sameIds {
                // Rows of another thread keep their view (a switch back finds them ready) until the cap.
                let gone = Set(oldIds).subtracting(ids)
                for id in gone where mounted.contains(id) {
                    hosts[id]?.box.removeFromSuperview()
                    mounted.remove(id)
                }
                if hosts.count > maxHosts { evictHosts() }
            }

            guard ready else {
                pendingEnd = true
                sv.needsLayout = true
                return
            }
            if pendingEnd {
                sv.needsLayout = true
                return
            }
            // New rows at the end: stay pinned to the end if it was there. Older history added above:
            // nothing moves, `relayout` keeps the first visible row in place.
            let appended = ids.count > oldIds.count && lastContentId(ids) != lastContentId(oldIds)
            let wasAtEnd = preAnchor?.atEnd ?? true
            if changed { relayout(anchor: .some(preAnchor)) }
            if appended && wasAtEnd && restore == nil {
                DispatchQueue.main.async { [weak self] in self?.scrollToEnd(animated: false) }
            }
            if restore != nil { applyRestore() }
        }

        private func lastContentId(_ list: [String]) -> String? {
            let tailIds = Set(tail.map(\.id))
            return list.last { !tailIds.contains($0) }
        }

        private func hosted(id: String, _ i: Int) -> MacTimelineHosted {
            MacTimelineHosted(id: id, width: columnWidth, content: content(i)) { [weak self] id, h in self?.reported(id: id, height: h) }
        }

        private func host(for id: String) -> MacTimelineHost {
            if let h = hosts[id] { return h }
            let i = index[id] ?? 0
            let root = hosted(id: id, i)
            let box: MacTimelineRowBox
            if let reused = pool.popLast() {
                // Recycled: the view of a row that left takes the new row (identity reset by `.id(id)` in
                // MacTimelineHosted, no state passes from one row to the other).
                reused.hosting.rootView = root
                box = reused
            } else {
                box = MacTimelineRowBox(hosting: MacTimelineHostingView(rootView: root))
            }
            box.rowHidden = false
            let h = MacTimelineHost(box: box, token: token(i), context: contextKey)
            h.fixedKey = spec(i).fixed?.key
            hosts[id] = h
            if hosts.count > maxHosts { evictHosts() }
            return h
        }

        private func dropHost(_ id: String) {
            guard let h = hosts.removeValue(forKey: id) else { return }
            h.box.removeFromSuperview()
            mounted.remove(id)
            if pool.count < maxPool {
                // Emptied: a recycled view keeps neither images nor text of its last row.
                h.view.rootView = MacTimelineHosted(id: "", width: 0, content: AnyView(EmptyView())) { _, _ in }
                pool.append(h.box)
            }
        }

        /// Frees the views of rows not mounted: rows of other threads first, then the farthest from the viewport.
        private func evictHosts() {
            let center = offsetY + viewportHeight / 2
            let victims = hosts.keys.filter { !mounted.contains($0) }
                .sorted { a, b in
                    let ia = index[a], ib = index[b]
                    if (ia == nil) != (ib == nil) { return ia == nil }
                    return abs(y(of: a) - center) > abs(y(of: b) - center)
                }
                .prefix(max(0, hosts.count - maxHosts * 3 / 4))
            for id in victims { dropHost(id) }
        }

        private func y(of id: String) -> CGFloat {
            guard let i = index[id], i < ys.count else { return 0 }
            return ys[i]
        }

        // MARK: Stack

        /// A row that opens or closes frame by frame (live line, issue #23) brings its space with it.
        private func gap(_ h: CGFloat) -> CGFloat { min(spacing, max(0, h - 1.5) * 2) }

        private func cachedHeight(_ i: Int) -> CGFloat? {
            heights.height(ids[i], width: columnWidth) { version(i) }
        }

        private func height(_ i: Int) -> CGFloat {
            cachedHeight(i) ?? (measuredCount > 0 ? (measuredSum / measuredCount).rounded() : Self.estimate)
        }

        /// Positions, content height and the frames of the mounted views.
        private func rebuild() {
            ys.removeAll(keepingCapacity: true)
            hs.removeAll(keepingCapacity: true)
            ys.reserveCapacity(ids.count)
            hs.reserveCapacity(ids.count)
            var y = top
            for i in ids.indices {
                let h = height(i)
                ys.append(y)
                hs.append(h)
                y += h + gap(h)
            }
            fixTotal()
            updateDocumentSize()
            layoutMounted()
        }

        private func layoutMounted() {
            minimapRange = 0..<0 // positions may have moved: frames published again
            updateVisibility()
        }

        private func targetFrame(_ i: Int) -> NSRect {
            NSRect(x: columnLeft, y: ys[i], width: columnWidth, height: hs[i])
        }

        /// End of the content: bottom of the last non-empty row, then the room of the floating composer.
        private func fixTotal() {
            guard !ys.isEmpty, ys.count == hs.count else { total = top + bottomPad; return }
            var i = ys.count - 1
            while i > 0 && hs[i] <= 1.5 { i -= 1 }
            total = ys[i] + hs[i] + bottomPad - (i > 0 ? spacing - gap(hs[i]) : 0)
        }

        /// First row whose bottom is below `y`.
        private func firstIndex(maxYAbove y: CGFloat) -> Int {
            var lo = 0, hi = ys.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if ys[mid] + hs[mid] < y { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }

        private func indices(minY: CGFloat, maxY: CGFloat) -> Range<Int> {
            let a = firstIndex(maxYAbove: minY)
            var b = a
            while b < ys.count, ys[b] <= maxY { b += 1 }
            return a..<b
        }

        /// Mounts the rows near the viewport, unmounts the farthest past `maxMounted`.
        private func updateMounted(mountScreens: CGFloat = 1.5) {
            guard let doc, ready, !ys.isEmpty, ys.count == ids.count else { return }
            let top = offsetY, h = viewportHeight
            for id in mounted where index[id] == nil {
                hosts[id]?.box.removeFromSuperview()
                mounted.remove(id)
            }
            if mounted.count > Self.maxMounted {
                let center = top + h / 2
                let near = indices(minY: top - h * mountScreens, maxY: top + h * (1 + mountScreens))
                let victims = mounted.compactMap { id -> (String, CGFloat)? in
                    guard let i = index[id], !near.contains(i) else { return nil }
                    return (id, abs(ys[i] - center))
                }.sorted { $0.1 > $1.1 }.prefix(mounted.count - Self.maxMounted * 3 / 4)
                for (id, _) in victims {
                    hosts[id]?.box.removeFromSuperview()
                    mounted.remove(id)
                }
            }
            let want = indices(minY: top - h * mountScreens, maxY: top + h * (1 + mountScreens))
            for i in want where !mounted.contains(ids[i]) {
                let id = ids[i]
                let host = host(for: id)
                host.box.place(targetFrame(i))
                doc.addSubview(host.box)
                mounted.insert(id)
            }
            updateVisibility()
            publishMinimap()
        }

        /// Only rows near the viewport are visible; mounted rows farther away are hidden, so SwiftUI does not
        /// keep them current while scrolling and accessibility walks only what is on screen.
        /// Hidden rows are not moved either: moving a view posts geometry notifications through its whole
        /// subtree (every text view of a long reply), so a hidden row takes its place only when it shows again.
        private func updateVisibility() {
            guard ys.count == ids.count else { return }
            let minY = offsetY - viewportHeight * 0.5, maxY = offsetY + viewportHeight * 1.5
            for id in mounted {
                guard let i = index[id], let v = hosts[id]?.box else { continue }
                let hidden = ys[i] + hs[i] < minY || ys[i] > maxY
                if !hidden { v.place(targetFrame(i)) }
                if v.rowHidden != hidden { v.rowHidden = hidden }
            }
        }

        /// Minimap: rows near the viewport and the scroll position, in the content's coordinates.
        private func publishMinimap() {
            if inApply {
                guard !minimapScheduled else { return }
                minimapScheduled = true
                DispatchQueue.main.async { [weak self] in
                    self?.minimapScheduled = false
                    self?.publishMinimap()
                }
                return
            }
            guard let minimap, ys.count == ids.count, !ys.isEmpty else { return }
            let top = offsetY, h = viewportHeight
            if abs(minimap.contentTop + top) > 0.25 { minimap.contentTop = -top }
            if abs(minimap.contentHeight - total) > 0.25 { minimap.contentHeight = total }
            let range = indices(minY: top - h, maxY: top + 2 * h)
            guard range != minimapRange else { return }
            minimapRange = range
            var frames: [String: ClosedRange<CGFloat>] = [:]
            for i in range where isBlock(i) && hs[i] > 1.5 { frames[ids[i]] = ys[i]...(ys[i] + hs[i]) }
            minimap.replaceFrames(frames)
        }

        // MARK: Measure

        /// Measures a row at the column width (once per id, width and content version).
        @discardableResult
        private func measure(_ i: Int) -> Bool {
            guard ready, i < ids.count, cachedHeight(i) == nil else { return false }
            let id = ids[i]
            let state = timelineSignposter.beginInterval("measure")
            let host = host(for: id)
            if abs(host.view.frame.width - columnWidth) > 0.5 { host.view.setFrameSize(NSSize(width: columnWidth, height: host.view.frame.height)) }
            host.view.sizingOptions = [.intrinsicContentSize]
            let h = max(1, ceil(host.view.intrinsicContentSize.height))
            host.view.sizingOptions = []
            timelineSignposter.endInterval("measure", state)
            setHeight(i, h)
            measuredSum += h
            measuredCount += 1
            // Measured far from the viewport while the view cache is nearly full: its view is not kept.
            if hosts.count > maxHosts * 3 / 4, !mounted.contains(id), i < ys.count, abs(ys[i] - offsetY) > viewportHeight * 4 {
                dropHost(id)
            }
            return true
        }

        /// Measures every row on screen, then the margin while the budget lasts.
        private func ensureMeasured(margin: CGFloat, budget: CFTimeInterval) {
            guard ready, !ys.isEmpty else { return }
            for _ in 0..<4 {
                let top = offsetY, h = viewportHeight
                guard indices(minY: top - margin, maxY: top + h + margin).contains(where: { cachedHeight($0) == nil }) else { break }
                var did = false
                batch {
                    let top = offsetY, h = viewportHeight
                    let visible = indices(minY: top, maxY: top + h)
                    for i in visible where measure(i) { did = true }
                    let start = CACurrentMediaTime()
                    for i in indices(minY: top - margin, maxY: top + h + margin) where !visible.contains(i) {
                        if CACurrentMediaTime() - start > budget { break }
                        if measure(i) { did = true }
                    }
                }
                guard did else { break }
            }
        }

        // MARK: Incremental layout

        /// New height of a row: only the positions below it move. A row entirely above the viewport adds its
        /// change to the scroll offset, applied at the end of the batch.
        private func setHeight(_ i: Int, _ h: CGFloat) {
            heights.set(ids[i], width: columnWidth, version: version(i), height: h)
            guard hs.count == ids.count, i < hs.count else { return }
            let d = (h + gap(h)) - (hs[i] + gap(hs[i]))
            guard abs(d) > 0.25 else { return }
            if ys[i] + hs[i] < offsetY { pendingOffsetDelta += d }
            hs[i] = h
            var k = i + 1
            while k < ys.count { ys[k] += d; k += 1 }
        }

        /// Applies a batch of height changes: content size, mounted frames, scroll (pinned to the end, or
        /// moved by the rows above the viewport), mounted views.
        private func batch(_ body: () -> Void) {
            let atEnd = distanceToEnd() < 2
            pendingOffsetDelta = 0
            let was = adjusting
            adjusting = true
            body()
            fixTotal()
            updateDocumentSize()
            layoutMounted()
            if atEnd && !liveScrolling && !pendingEnd && restore == nil {
                setOffset(endOffset())
            } else if abs(pendingOffsetDelta) > 0.25 {
                setOffset(offsetY + pendingOffsetDelta)
            }
            clampPastEnd()
            pendingOffsetDelta = 0
            if !pendingEnd { updateMounted() }
            adjusting = was
        }

        /// The row that must stay still: the first block row on screen. Fixed rows at the top ("Load earlier
        /// turns", header) stay at the top when older history arrives: anchoring on them would jump to it.
        private func anchorIndex(topY: CGFloat) -> Int? {
            guard !ys.isEmpty else { return nil }
            let first = min(firstIndex(maxYAbove: topY), ys.count - 1)
            var i = first
            while i < ys.count, ys[i] < topY + viewportHeight {
                if isBlock(i) { return i }
                i += 1
            }
            return first
        }

        /// Current anchor (id and position of the first block row on screen, pinned to the end or not), read
        /// BEFORE `ids` change: afterwards the indices no longer match the positions.
        private func currentAnchor() -> (id: String?, y: CGFloat, atEnd: Bool)? {
            guard ready, !pendingEnd, ys.count == ids.count, !ys.isEmpty else { return nil }
            let i = anchorIndex(topY: offsetY)
            return (i.map { ids[$0] }, i.map { ys[$0] } ?? 0, distanceToEnd() < 2)
        }

        private func relayout(anchor pre: (id: String?, y: CGFloat, atEnd: Bool)?? = nil) {
            let a = pre ?? currentAnchor()
            let atEnd = a?.atEnd ?? (distanceToEnd() < 2)
            let was = adjusting
            adjusting = true
            rebuild()
            if atEnd && !liveScrolling && restore == nil {
                setOffset(endOffset())
            } else if let id = a?.id, let old = a?.y, let i = index[id], i < ys.count {
                let d = ys[i] - old
                if abs(d) > 0.25 { setOffset(offsetY + d) }
            }
            clampPastEnd()
            ensureMeasured(margin: 0, budget: 0)
            updateMounted()
            adjusting = was
        }

        /// Height reported by the row itself (fold opened, image loaded, streamed text).
        private func reported(id: String, height raw: CGFloat) {
            guard let i = index[id], mounted.contains(id), ready else { return }
            guard let host = hosts[id], abs(host.view.frame.width - columnWidth) < 0.5 else { return }
            let h = max(1, ceil(raw))
            if let old = cachedHeight(i), abs(old - h) < 0.5 { pendingReports[id] = nil; return }
            guard !pendingEnd else {
                heights.set(id, width: columnWidth, version: version(i), height: h)
                return
            }
            // Every row laid out in the same pass reports at once: one batch for all of them.
            pendingReports[id] = h
            guard !reportScheduled else { return }
            reportScheduled = true
            DispatchQueue.main.async { [weak self] in self?.flushReports() }
        }

        private func flushReports() {
            reportScheduled = false
            let reports = pendingReports
            pendingReports = [:]
            guard !reports.isEmpty, ready, !pendingEnd else { return }
            batch {
                for (id, h) in reports {
                    if let i = index[id], mounted.contains(id) { setHeight(i, h) }
                }
            }
        }

        private func scrollWillLayout() {
            guard let sv = scroll, ready, !adjusting else { return }
            let vh = viewportHeight
            if abs(vh - lastViewportHeight) > 0.5 {
                // Taller or shorter viewport (window, find bar): stay at the end if it was there.
                let wasStuck = stuckToEnd
                lastViewportHeight = vh
                if !pendingEnd {
                    updateDocumentSize()
                    if wasStuck && !liveScrolling {
                        DispatchQueue.main.async { [weak self] in
                            guard let self else { return }
                            self.setOffset(self.endOffset())
                            self.updateMounted()
                        }
                    }
                }
            }
            if abs((doc?.frame.width ?? 0) - sv.contentView.bounds.width) > 0.5, !pendingEnd { updateDocumentSize() }
            guard pendingEnd, !ids.isEmpty else { return }
            open()
        }

        /// Opening a thread: measures only the last screen and a half, lands on the end (or on the restored
        /// position after a crash); the rest is measured at rest or as it nears the viewport.
        private func open() {
            pendingEnd = false
            adjusting = true
            measureTail()
            rebuild()
            setOffset(endOffset())
            updateMounted()
            adjusting = false
            stuckToEnd = true
            if restore != nil { applyRestore() }
            schedulePrewarm(after: 0.25)
        }

        private func measureTail() {
            var acc: CGFloat = 0
            var i = ids.count - 1
            while i >= 0 && acc < viewportHeight * 1.5 {
                measure(i)
                acc += height(i) + spacing
                i -= 1
            }
        }

        // MARK: Scroll restore

        /// Scrolls to the remembered row once it is loaded; asks for the page around it when it is older than
        /// the loaded pages. Gives up (stays at the end) after 10 seconds.
        private func applyRestore() {
            guard let r = restore, ready, !pendingEnd else { return }
            if let i = index[r.rowId], i < ys.count {
                restore = nil
                let was = adjusting
                adjusting = true
                batch { for k in max(0, i - 3)...min(ids.count - 1, i + 8) { measure(k) } }
                let y = min(max(0, ys[i] + CGFloat(r.offset)), endOffset())
                setOffset(y)
                stuckToEnd = distanceToEnd() < 2
                updateMounted()
                adjusting = was
                ensureMeasured(margin: viewportHeight, budget: 0.004)
                return
            }
            if CACurrentMediaTime() > restoreDeadline { restore = nil; return }
            if !restoreLoadAsked, let ordinal = r.ordinal, let threadId {
                restoreLoadAsked = true
                loadAround(threadId, ordinal)
            }
        }

        /// Remembers the row at the top of the viewport, a moment after the scroll stops.
        private func scheduleSave() {
            guard !saveScheduled, threadId != nil else { return }
            saveScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                self.saveScheduled = false
                if self.liveScrolling || CACurrentMediaTime() - self.lastScrollTime < 0.3 {
                    self.scheduleSave()
                    return
                }
                self.savePosition()
            }
        }

        private func savePosition() {
            guard let threadId, ready, !pendingEnd, restore == nil, ys.count == ids.count, !ys.isEmpty,
                  let i = anchorIndex(topY: offsetY), isBlock(i) else { return }
            let p = ThreadScrollMemory.Position(rowId: ids[i], ordinal: blockOrdinal(i - head.count),
                                                offset: Double(offsetY - ys[i]), atEnd: distanceToEnd() < 2)
            ThreadScrollMemory.shared.save(p, threadId: threadId)
        }

        // MARK: Idle prewarm

        private func schedulePrewarm(after delay: TimeInterval) {
            guard !prewarmScheduled else { return }
            prewarmScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.prewarmScheduled = false
                self?.prewarmTick()
            }
        }

        private func prewarmTick() {
            guard let doc, scroll?.window != nil, ready, !ys.isEmpty, !pendingEnd else { return }
            if liveScrolling || CACurrentMediaTime() - lastScrollTime < 0.15 {
                schedulePrewarm(after: 0.2)
                return
            }
            let center = min(firstIndex(maxYAbove: offsetY + viewportHeight / 2), ids.count - 1)
            let start = CACurrentMediaTime()
            var remaining = false
            let limit = min(ids.count, Self.prewarmRows)
            var step = 0
            batch {
                outer: while step < limit {
                    for i in [center - step, center + step] where i >= 0 && i < ids.count && cachedHeight(i) == nil {
                        if CACurrentMediaTime() - start > 0.005 { remaining = true; break outer }
                        measure(i)
                    }
                    step += 1
                }
            }
            if remaining {
                schedulePrewarm(after: 0.03)
                return
            }
            // Everything near is measured: mount the views of the screens around, hidden, in small batches.
            let m: CGFloat = 4
            let near = indices(minY: offsetY - viewportHeight * m, maxY: offsetY + viewportHeight * (1 + m))
            let mountStart = CACurrentMediaTime()
            var more = false
            for i in near where !mounted.contains(ids[i]) {
                if mounted.count >= Self.maxMounted { break }
                if CACurrentMediaTime() - mountStart > 0.004 { more = true; break }
                let id = ids[i]
                let host = host(for: id)
                host.box.place(targetFrame(i))
                host.box.rowHidden = true
                doc.addSubview(host.box)
                mounted.insert(id)
            }
            updateVisibility()
            if more { schedulePrewarm(after: 0.03) }
        }

        // MARK: Scrolling

        /// A row above or on screen got shorter while the view was not pinned to the end: the content shrank
        /// under the offset. Keeps the offset within the content.
        private func clampPastEnd() {
            guard !liveScrolling else { return }
            let end = endOffset()
            if offsetY > end + 0.5 { setOffset(end) }
        }

        func scrollToEnd(animated: Bool) {
            guard ready, !ids.isEmpty, !pendingEnd else { return }
            let was = adjusting
            adjusting = true
            measureTail()
            rebuild()
            adjusting = was
            animate(to: endOffset(), animated: animated)
        }

        /// Scrolls to a row by id (a block id, or an item inside a "Worked for" block). The row and its
        /// neighbours are measured first (exact position even far in the history); the end of the animation
        /// corrects the position if a measure moved the row meanwhile.
        func scroll(to id: String, anchor: MacTimelineAnchor, animated: Bool) {
            guard ready, !pendingEnd, let i = rowIndex(for: id), i < ys.count else { return }
            batch { for k in max(0, i - 3)...min(ids.count - 1, i + 6) { measure(k) } }
            scrollTarget = animated ? (ids[i], anchor) : nil
            animate(to: targetOffset(i, anchor), animated: animated)
        }

        private func rowIndex(for id: String) -> Int? {
            if let i = index[id] { return i }
            guard let b = TimelineBlockCache.last.first(where: { $0.holds(id) }) else { return nil }
            return index[b.id]
        }

        private func targetOffset(_ i: Int, _ anchor: MacTimelineAnchor) -> CGFloat {
            let visible = viewportHeight - floatingInset
            let y: CGFloat = switch anchor {
            case .top: ys[i] - 8
            case .center: ys[i] + min(hs[i], visible) / 2 - visible / 2
            }
            return min(max(0, y), endOffset())
        }

        private func animate(to y: CGFloat, animated: Bool) {
            guard let sv = scroll else { return }
            if !animated {
                setOffset(y)
                stuckToEnd = distanceToEnd() < 2
                updateMounted()
                return
            }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.3
                ctx.allowsImplicitAnimation = true
                sv.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: y))
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let sv = self.scroll else { return }
                    sv.reflectScrolledClipView(sv.contentView)
                    self.didEndScrollAnimation()
                }
            })
        }

        private func didEndScrollAnimation() {
            defer { schedulePrewarm(after: 0.15); scheduleSave() }
            guard let t = scrollTarget, let i = index[t.id], i < ys.count else { return }
            scrollTarget = nil
            let y = targetOffset(i, t.anchor)
            if abs(y - offsetY) > 2 {
                setOffset(y)
                ensureMeasured(margin: 0, budget: 0)
                updateMounted()
            }
        }

        private func didScroll() {
            guard !adjusting else { return }
            lastScrollTime = CACurrentMediaTime()
            if !pendingEnd && ready {
                // Rows about to show: measured a screen ahead, short budget while scrolling.
                ensureMeasured(margin: viewportHeight, budget: 0.002)
                adjusting = true
                updateMounted()
                adjusting = false
                scheduleSave()
            }
            stuckToEnd = distanceToEnd() < 2
            updateFar()
        }
    }
}

/// Scroll view of the timeline: tells the coordinator before each layout (known size, thread opening).
final class MacTimelineScrollView: NSScrollView {
    var onLayout: (() -> Void)?

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }

    override func layout() {
        onLayout?()
        super.layout()
    }
}

typealias MacTimelineHostingView = NSHostingView<MacTimelineHosted>

/// A row in the stack: a clipping box at the row's exact frame, holding the row's SwiftUI view.
///
/// A row that grows while it shows (streamed reply, fold opened) gets a SwiftUI view taller than the row, with
/// room to spare, its content at the top. Its next growth then moves only the box: the SwiftUI view keeps its
/// size, so a streamed reply is laid out once per chunk, not a second time for its new height (a new height
/// moves every text view of the reply). The box clips the spare room, for drawing and for clicks (rows below
/// stay clickable). Other rows keep a view of their exact height.
final class MacTimelineRowBox: NSView {
    let hosting: MacTimelineHostingView

    init(hosting: MacTimelineHostingView) {
        self.hosting = hosting
        super.init(frame: .zero)
        clipsToBounds = true
        autoresizesSubviews = false
        // No sizing option: with `.intrinsicContentSize` the view also computes its ideal size on every update.
        // Its height comes from `MacTimelineHeightLayout` (reported) or from `measure` (option on for the reading).
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        hosting.translatesAutoresizingMaskIntoConstraints = true
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    /// Hides the box and the SwiftUI view itself: a hosting view keeps rendering and updating while only an
    /// ancestor is hidden (the rows mounted around the viewport would all stay live).
    var rowHidden: Bool {
        get { isHidden }
        set {
            if isHidden != newValue { isHidden = newValue }
            if hosting.isHidden != newValue { hosting.isHidden = newValue }
        }
    }

    /// Row frame in the stack. A row growing on screen gets a SwiftUI view a quarter taller (in steps of
    /// 128 pt); placed anew (mounted, recycled) or shrunk below half of it, its exact height again.
    func place(_ f: NSRect) {
        let growing = superview != nil && !isHidden && frame.height > 1 && f.height > frame.height + 0.5
        if frame != f { frame = f }
        let current = hosting.frame.height
        var height = current
        if growing && f.height > current {
            height = ((f.height * 1.25) / 128).rounded(.up) * 128
        } else if !growing && (f.height > current || f.height < current * 0.5 || superview == nil || isHidden) {
            height = f.height
        }
        let target = NSRect(x: 0, y: 0, width: f.width, height: height)
        if hosting.frame != target { hosting.frame = target }
    }
}

/// Content of the timeline: rows laid out from the top.
final class MacTimelineDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// The SwiftUI view of one row, kept while the row exists.
@MainActor
final class MacTimelineHost {
    let box: MacTimelineRowBox
    var view: MacTimelineHostingView { box.hosting }
    var token: MacTimelineToken?
    var fixedKey: AnyHashable?
    var context: Int
    init(box: MacTimelineRowBox, token: MacTimelineToken?, context: Int) {
        self.box = box
        self.token = token
        self.context = context
    }
}

/// A row's content: at the top at its ideal height for the column width, height reported on each change.
/// A `Layout` rather than onGeometryChange: it depends on the size only, not on the scroll position.
struct MacTimelineHosted: View {
    let id: String
    let width: CGFloat
    let content: AnyView
    let report: @MainActor @Sendable (String, CGFloat) -> Void

    var body: some View {
        MacTimelineHeightLayout(id: id, report: report) {
            content.id(id).frame(width: width, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
    }
}

struct MacTimelineHeightLayout: Layout {
    let id: String
    let report: @MainActor @Sendable (String, CGFloat) -> Void

    final class Cache { var last: CGFloat = -1 }
    func makeCache(subviews: Subviews) -> Cache { Cache() }
    func updateCache(_ cache: inout Cache, subviews: Subviews) {}

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard let v = subviews.first else { return .zero }
        let s = v.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        // Fills the view (taller than the row, see `MacTimelineRowBox`), content at the top. Without a
        // height (`measure`), the content's own height.
        let fill = proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? 0
        return CGSize(width: proposal.width ?? s.width, height: max(s.height, fill))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard let v = subviews.first else { return }
        let p = ProposedViewSize(width: bounds.width, height: nil)
        let h = v.sizeThatFits(p).height
        v.place(at: bounds.origin, anchor: .topLeading, proposal: p)
        if abs(h - cache.last) > 0.25 {
            cache.last = h
            let id = id, report = report
            DispatchQueue.main.async { report(id, h) }
        }
    }
}

/// Measured heights, by row id, column width and content version.
final class MacTimelineHeights {
    private var store: [String: (width: CGFloat, version: Int, height: CGFloat)] = [:]
    func height(_ id: String, width: CGFloat, version: () -> Int) -> CGFloat? {
        guard let e = store[id], abs(e.width - width) < 0.5, e.version == version() else { return nil }
        return e.height
    }
    func set(_ id: String, width: CGFloat, version: Int, height: CGFloat) { store[id] = (width, version, height) }
    func forget(_ ids: [String]) { for id in ids { store[id] = nil } }
}
