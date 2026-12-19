import Foundation
import Testing
@testable import FondationKit

/// A failed shell refresh must not flip a live environment to offline: the iOS Usage tab showed
/// "Connect an environment to see usage." while chats on the same daemon kept working.
@MainActor
@Suite struct ShellRefreshFailureTests {
    @Test func failureWithLiveStreamKeepsTheEnvironmentConnected() {
        #expect(FondationStoreViewModel.shellFailureMeansOffline(streamLive: true) == false)
    }

    @Test func failureWithoutStreamMarksTheEnvironmentOffline() {
        #expect(FondationStoreViewModel.shellFailureMeansOffline(streamLive: false))
    }

    /// End to end on the store: nothing listens on the port and no stream is open, so the refresh
    /// failure is a real outage and the store reports it.
    @Test func unreachableDaemonWithoutStreamIsOffline() async {
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:1")!)
        store.isConnected = true
        await store.refreshShell()
        #expect(store.isConnected == false)
        #expect(store.lastError != nil)
    }
}
