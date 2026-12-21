import XCTest
@testable import FondationKit

/// `GET /api/providers` tolerance (pilot 2026-12-15 follow-up): a cold launch shows the providers
/// cached for this daemon, and a failed refresh (here a closed port) keeps them.
@MainActor
final class ProvidersCacheTests: XCTestCase {
    func testCachedProvidersSurviveAFailedRefresh() async throws {
        let base = URL(string: "http://127.0.0.1:9/providers-cache-test-\(UUID().uuidString)")!
        let cache = FondationStoreViewModel.providersCacheURL(for: base)
        defer { try? FileManager.default.removeItem(at: cache) }
        let cached = [ProviderInstanceStatus(instanceId: "claude-default", label: "Claude", driverKind: "claude",
                                             available: true, version: nil, defaultModel: nil, models: [])]
        try JSONEncoder().encode(cached).write(to: cache)

        let store = FondationStoreViewModel(baseURL: base)
        XCTAssertEqual(store.providers.map(\.instanceId), ["claude-default"])

        await store.refreshProviders()
        XCTAssertEqual(store.providers.map(\.instanceId), ["claude-default"])
    }

    func testProvidersCacheIsPerDaemon() {
        let a = FondationStoreViewModel.providersCacheURL(for: URL(string: "http://127.0.0.1:7433")!)
        let b = FondationStoreViewModel.providersCacheURL(for: URL(string: "http://192.168.1.20:7433")!)
        XCTAssertNotEqual(a, b)
        // On the Mac the loopback daemon is one daemon whatever its port (DaemonIdentity, #8);
        // on iPhone and iPad each Fondation Connect machine keeps its own loopback port.
        let otherPort = FondationStoreViewModel.providersCacheURL(for: URL(string: "http://127.0.0.1:50338")!)
        #if os(macOS)
        XCTAssertEqual(a, otherPort)
        #else
        XCTAssertNotEqual(a, otherPort)
        #endif
        XCTAssertTrue(a.lastPathComponent.hasPrefix("fondation-providers-cache-v1-"))
        XCTAssertEqual(FondationStoreViewModel.providersRetryDelays.count, 3)
    }
}
