import Testing
@testable import FondationKit

@MainActor @Suite struct NetworkReturnTests {
    @Test func onlyAReturnAfterACutCounts() {
        let n = NetworkReturn(watching: false)
        n.path(true)
        n.path(true) // another interface
        #expect(n.count == 0)
        n.path(false)
        #expect(n.count == 0)
        n.path(true)
        #expect(n.count == 1)
        n.path(false); n.path(false); n.path(true)
        #expect(n.count == 2)
    }

    @Test func anAppOpenedOfflineSeesTheNetworkComeBack() {
        let n = NetworkReturn(watching: false)
        n.path(false)
        n.path(true)
        #expect(n.count == 1)
    }
}
