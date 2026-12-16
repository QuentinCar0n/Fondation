import Foundation
import Testing
@testable import FondationKit

@Suite struct LaunchSessionTests {
    private func session() -> (LaunchSession, UserDefaults, String) {
        let name = "launch-session-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        return (LaunchSession(defaults: d, prefix: "t."), d, name)
    }

    @Test func cleanQuitDoesNotRestore() {
        let (s, d, name) = session()
        defer { d.removePersistentDomain(forName: name) }
        #expect(s.begin() == nil) // first launch ever
        s.remember(threadId: "t1", baseURL: URL(string: "http://127.0.0.1:7433")!)
        s.endCleanly()
        #expect(s.begin() == nil)
    }

    @Test func crashRestoresTheOpenThreadOnce() {
        let (s, d, name) = session()
        defer { d.removePersistentDomain(forName: name) }
        _ = s.begin()
        s.remember(threadId: "t1", baseURL: URL(string: "http://127.0.0.1:7433")!)
        // No endCleanly: the process died.
        #expect(s.begin() == LaunchSession.Place(threadId: "t1", baseURL: "http://127.0.0.1:7433"))
        s.endCleanly()
        #expect(s.begin() == nil)
    }

    @Test func draftOnScreenRestoresNothing() {
        let (s, d, name) = session()
        defer { d.removePersistentDomain(forName: name) }
        _ = s.begin()
        s.remember(threadId: "t1", baseURL: URL(string: "http://127.0.0.1:7433")!)
        s.remember(threadId: nil, baseURL: URL(string: "http://127.0.0.1:7433")!)
        #expect(s.begin() == nil)
    }

    @Test func backgroundThenResumeCountsAsRunning() {
        let (s, d, name) = session()
        defer { d.removePersistentDomain(forName: name) }
        _ = s.beginRun()
        s.endCleanly() // iOS: to the background
        s.resume() // back to the foreground, then killed
        #expect(s.beginRun())
    }

    @MainActor @Test func storeRestoresOnlyAKnownThreadOfTheSameDaemon() {
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:59999")!)
        let other = LaunchSession.Place(threadId: "x", baseURL: "http://127.0.0.1:7433")
        #expect(!store.restore(other))
        let unknown = LaunchSession.Place(threadId: "missing-thread", baseURL: "http://127.0.0.1:59999")
        #expect(!store.restore(unknown))
        #expect(store.selectedThreadId != "missing-thread")
        #expect(!store.restore(nil))
    }
}
