import Foundation
import Testing
@testable import FondationKit

@MainActor
@Suite struct ThreadScrollPositionTests {
    private let base = "http://127.0.0.1:7433"

    private func defaults() -> (UserDefaults, String) {
        let name = "scroll-positions-tests-\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    private func pos(_ thread: String = "t1", row: String = "r5", item: String? = "i5", ordinal: UInt64? = 50,
                     offset: Double = 40, atEnd: Bool = false, at ms: Int64 = 1) -> ThreadScrollPosition {
        ThreadScrollPosition(threadId: thread, baseURL: base, rowId: row, itemId: item, ordinal: ordinal,
                             offset: offset, atEnd: atEnd, savedAtMs: ms)
    }

    // MARK: Trigger

    @Test func crashAlwaysRestores() {
        #expect(ThreadScrollRestore.trigger(uncleanExit: true, lastCleanEnd: nil, window: 600) == .crash)
    }

    @Test func coldLaunchSoonAfterBackgroundIsAnEviction() {
        let now = Date()
        #expect(ThreadScrollRestore.trigger(uncleanExit: false, lastCleanEnd: now.addingTimeInterval(-120),
                                            now: now, window: 600) == .evicted)
    }

    @Test func normalLaunchRestoresNothing() {
        let now = Date()
        #expect(ThreadScrollRestore.trigger(uncleanExit: false, lastCleanEnd: nil, now: now, window: 600) == nil)
        #expect(ThreadScrollRestore.trigger(uncleanExit: false, lastCleanEnd: now.addingTimeInterval(-3600),
                                            now: now, window: 600) == nil)
        // Clock moved backwards: no guess.
        #expect(ThreadScrollRestore.trigger(uncleanExit: false, lastCleanEnd: now.addingTimeInterval(60),
                                            now: now, window: 600) == nil)
    }

    @Test func launchSessionRemembersWhenItWentToTheBackground() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        let s = LaunchSession(defaults: d, prefix: "t.")
        #expect(s.lastCleanEnd() == nil)
        _ = s.beginRun()
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        s.endCleanly(at: t)
        #expect(s.lastCleanEnd() == t)
        #expect(s.beginRun() == false)
    }

    // MARK: Plan

    private let rows: [(id: String, itemIds: [String])] = [
        (id: "i3", itemIds: ["i3"]), (id: "work_r1_i4", itemIds: ["i4", "i5"]), (id: "i6", itemIds: ["i6"]),
    ]

    @Test func rowOnThePageIsRestoredWithItsOffset() {
        let p = ThreadScrollRestore.plan(pos(row: "i6", offset: 12), rows: rows, firstOrdinal: 30, hasEarlier: true,
                                         pageIsCached: true, waited: 0, earlierLoads: 0)
        #expect(p == .row("i6", offset: 12))
    }

    @Test func regroupedRowIsFoundByItsItem() {
        let p = ThreadScrollRestore.plan(pos(row: "work_r1_i5", item: "i5"), rows: rows, firstOrdinal: 30,
                                         hasEarlier: false, pageIsCached: false, waited: 0, earlierLoads: 0)
        #expect(p == .row("work_r1_i4", offset: 40))
    }

    @Test func endOfThreadRestoresNothing() {
        let p = ThreadScrollRestore.plan(pos(row: "i6", atEnd: true), rows: rows, firstOrdinal: 30, hasEarlier: false,
                                         pageIsCached: false, waited: 0, earlierLoads: 0)
        #expect(p == .bottom)
    }

    @Test func offlineCopyWaitsForTheDaemonPageThenGivesUp() {
        let saved = pos(row: "old", item: "old", ordinal: 10)
        #expect(ThreadScrollRestore.plan(saved, rows: rows, firstOrdinal: 30, hasEarlier: true, pageIsCached: true,
                                         waited: 1, earlierLoads: 0) == .wait)
        // Still the offline copy after the wait: older pages are tried (they fail offline, then bottom).
        #expect(ThreadScrollRestore.plan(saved, rows: rows, firstOrdinal: 30, hasEarlier: true, pageIsCached: true,
                                         waited: ThreadScrollRestore.liveWait + 1, earlierLoads: 0) == .loadEarlier)
    }

    @Test func olderRowLoadsEarlierPagesUpToTheCap() {
        let saved = pos(row: "old", item: "old", ordinal: 10)
        #expect(ThreadScrollRestore.plan(saved, rows: rows, firstOrdinal: 30, hasEarlier: true, pageIsCached: false,
                                         waited: 0, earlierLoads: 0) == .loadEarlier)
        #expect(ThreadScrollRestore.plan(saved, rows: rows, firstOrdinal: 30, hasEarlier: true, pageIsCached: false,
                                         waited: 0, earlierLoads: ThreadScrollRestore.maxEarlierLoads) == .bottom)
        // Start of the thread reached, or the row is not older (deleted): bottom.
        #expect(ThreadScrollRestore.plan(saved, rows: rows, firstOrdinal: 30, hasEarlier: false, pageIsCached: false,
                                         waited: 0, earlierLoads: 0) == .bottom)
        #expect(ThreadScrollRestore.plan(pos(row: "gone", item: "gone", ordinal: 40), rows: rows, firstOrdinal: 30,
                                         hasEarlier: true, pageIsCached: false, waited: 0, earlierLoads: 0) == .bottom)
    }

    // MARK: Store

    @Test func notesAreWrittenOnFlushAndSurviveANewInstance() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        let s = ThreadScrollPositions(defaults: d, debounce: 60)
        s.note(pos(offset: 10))
        s.note(pos(offset: 20))
        s.note(pos(offset: 30))
        #expect(s.writes == 0) // debounced
        #expect(s.position(threadId: "t1", baseURL: base)?.offset == 30)
        s.flush()
        #expect(s.writes == 1)
        let again = ThreadScrollPositions(defaults: d)
        #expect(again.position(threadId: "t1", baseURL: base)?.offset == 30)
        #expect(again.position(threadId: "t1", baseURL: "http://other:1") == nil)
    }

    @Test func samePlaceDoesNotWriteAgain() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        let s = ThreadScrollPositions(defaults: d, debounce: 60)
        s.note(pos(offset: 10))
        s.flush()
        s.note(pos(offset: 10.4, at: 99))
        s.flush()
        #expect(s.writes == 1)
    }

    @Test func debouncedWriteHappensByItself() async throws {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        let s = ThreadScrollPositions(defaults: d, debounce: 0.05)
        s.note(pos(offset: 10))
        s.note(pos(offset: 20))
        // Await the debounced write itself: a fixed sleep raced the main actor under a busy full suite.
        let pending = try #require(s.pendingFlush)
        #expect(s.writes == 0)
        await pending.value
        #expect(s.writes == 1)
        #expect(s.pendingFlush == nil)
        #expect(ThreadScrollPositions(defaults: d).position(threadId: "t1", baseURL: base)?.offset == 20)
    }

    @Test func oldestThreadsAreDroppedPastTheCap() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        let s = ThreadScrollPositions(defaults: d, maxEntries: 3, debounce: 60)
        for i in 0..<5 { s.note(pos("t\(i)", at: Int64(i))) }
        s.flush()
        let again = ThreadScrollPositions(defaults: d)
        #expect(again.position(threadId: "t0", baseURL: base) == nil)
        #expect(again.position(threadId: "t1", baseURL: base) == nil)
        #expect(again.position(threadId: "t4", baseURL: base) != nil)
    }

    @Test func armedThreadKeepsItsSavedPositionUntilRestored() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        let s = ThreadScrollPositions(defaults: d, debounce: 60)
        s.note(pos(row: "r5", offset: 40))
        s.flush()
        s.arm(threadId: "t1")
        // The thread opens at its end before the restore: that report must not replace the position.
        s.note(pos(row: "r9", offset: 0, atEnd: true))
        #expect(s.restoreTarget(threadId: "t1", baseURL: base)?.rowId == "r5")
        #expect(s.restoreTarget(threadId: "t2", baseURL: base) == nil)
        s.finishRestore(threadId: "t1")
        #expect(s.restoreTarget(threadId: "t1", baseURL: base) == nil) // once
        s.note(pos(row: "r6", offset: 5))
        #expect(s.position(threadId: "t1", baseURL: base)?.rowId == "r6")
    }

    @Test func armingExpires() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        let s = ThreadScrollPositions(defaults: d, debounce: 60)
        let now = Date()
        s.arm(threadId: "t1", ttl: 10, now: now)
        #expect(s.isArmed("t1", now: now.addingTimeInterval(5)))
        #expect(!s.isArmed("t1", now: now.addingTimeInterval(11)))
    }

    @Test func positionAtTheEndRestoresNothingAndDisarms() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        let s = ThreadScrollPositions(defaults: d, debounce: 60)
        s.note(pos(atEnd: true))
        s.arm(threadId: "t1")
        #expect(s.restoreTarget(threadId: "t1", baseURL: base) == nil)
        #expect(!s.isArmed("t1"))
    }
}
