import Foundation
import Testing
@testable import FondationKit

@Suite struct ThreadScrollMemoryTests {
    private func memory() -> (ThreadScrollMemory, UserDefaults, String) {
        let name = "thread-scroll-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        return (ThreadScrollMemory(defaults: d, key: "t.scroll"), d, name)
    }

    @Test func savesAndReadsBackPerThread() {
        let (m, d, name) = memory()
        defer { d.removePersistentDomain(forName: name) }
        let a = ThreadScrollMemory.Position(rowId: "item-1", ordinal: 12, offset: 40, atEnd: false, savedAtMs: 1)
        let b = ThreadScrollMemory.Position(rowId: "work_r_x", ordinal: nil, offset: 0, atEnd: true, savedAtMs: 2)
        m.save(a, threadId: "t1")
        m.save(b, threadId: "t2")
        #expect(m.position(threadId: "t1") == a)
        #expect(m.position(threadId: "t2") == b)
        #expect(m.position(threadId: "t3") == nil)
        m.forget(threadId: "t1")
        #expect(m.position(threadId: "t1") == nil)
    }

    @Test func keepsOnlyTheNewestThreads() {
        let (m, d, name) = memory()
        defer { d.removePersistentDomain(forName: name) }
        for i in 0..<(ThreadScrollMemory.limit + 5) {
            m.save(.init(rowId: "r\(i)", ordinal: UInt64(i), offset: 0, atEnd: false, savedAtMs: Int64(i)), threadId: "t\(i)")
        }
        #expect(m.position(threadId: "t0") == nil)
        #expect(m.position(threadId: "t4") == nil)
        #expect(m.position(threadId: "t5")?.rowId == "r5")
        #expect(m.position(threadId: "t\(ThreadScrollMemory.limit + 4)") != nil)
    }

    @Test func restoresOnlyAfterAnUncleanEndAndAwayFromTheEnd() {
        let (m, d, name) = memory()
        defer { d.removePersistentDomain(forName: name) }
        let place = LaunchSession.Place(threadId: "t1", baseURL: "http://127.0.0.1:7433")
        #expect(m.restoreTarget(after: place) == nil) // never scrolled
        m.save(.init(rowId: "item-9", ordinal: 9, offset: 12, atEnd: false), threadId: "t1")
        #expect(m.restoreTarget(after: nil) == nil) // clean quit: no place
        let target = m.restoreTarget(after: place)
        #expect(target?.threadId == "t1")
        #expect(target?.position.rowId == "item-9")
        m.save(.init(rowId: "item-20", ordinal: 20, offset: 0, atEnd: true), threadId: "t1")
        #expect(m.restoreTarget(after: place) == nil) // at the end: opens at the end anyway
    }
}
