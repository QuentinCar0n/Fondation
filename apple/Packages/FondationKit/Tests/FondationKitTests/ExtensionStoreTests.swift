import Foundation
import Testing
@testable import FondationKit

@MainActor
struct ExtensionStoreTests {
    final class Fake: ExtensionStore {
        static let extensionId = "dev.fondation.echo"
        var resets = 0
        var core: FondationStoreViewModel?
        var events: [String] = []
        func attach(_ core: FondationStoreViewModel) { self.core = core }
        func reset() { resets += 1 }
        func handle(event: [String: Any]) { events.append(event["type"] as? String ?? "") }
    }

    final class Other: ExtensionStore {
        static let extensionId = "dev.fondation.other"
        var events = 0
        func attach(_ core: FondationStoreViewModel) {}
        func reset() {}
        func handle(event: [String: Any]) { events += 1 }
    }

    @Test func environmentSwitchResetsExtensionStores() {
        let stores = ExtensionStores()
        let fake = Fake()
        stores.register(fake)
        stores.register(Fake()) // same extension: ignored
        #expect(stores.extensionIds == ["dev.fondation.echo"])
        #expect(stores.store(Fake.self) === fake)
        let a = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:7491")!)
        stores.attach(a)
        #expect(fake.core === a && fake.resets == 0)
        stores.attach(a) // same daemon: nothing
        #expect(fake.resets == 0)
        let b = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:7492")!)
        stores.attach(b)
        #expect(fake.core === b && fake.resets == 1)
        b.baseURL = URL(string: "http://127.0.0.1:7493")!
        stores.environmentChanged()
        #expect(fake.resets == 2)
    }

    @Test func automationsStoreForgetsTheOldDaemon() {
        let stores = ExtensionStores()
        let automations = AutomationsStore(sample: [AutomationSummary(id: "a", name: "N")], details: [:], templates: [])
        stores.register(automations)
        let core = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:7494")!) // `api` is weak
        stores.attach(core)
        #expect(automations.api === core)
        #expect(automations.automations.isEmpty) // the sample belonged to no daemon
    }

    @Test func eventsFanOutOnlyToEnabledExtensions() {
        let stores = ExtensionStores()
        let fake = Fake(), other = Other()
        stores.register(fake)
        stores.register(other)
        let catalog = ExtensionCatalog(sample: [
            ExtensionInfo(id: "dev.fondation.echo", name: "Echo", enabled: true),
            ExtensionInfo(id: "dev.fondation.other", name: "Other", enabled: false),
        ])
        stores.fanOut(event: ["type": "extension.echo.ping"], catalog: catalog)
        #expect(fake.events == ["extension.echo.ping"])
        #expect(other.events == 0)
    }
}
