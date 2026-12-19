import Foundation

/// State an extension keeps beside the core store (`FondationStoreViewModel`): it borrows the
/// core's base URL and authenticated session, forgets everything when the daemon changes, and
/// receives the live events while its extension is enabled.
@MainActor
public protocol ExtensionStore: AnyObject {
    static var extensionId: String { get }
    /// Points the store at `core` (the daemon it talks to).
    func attach(_ core: FondationStoreViewModel)
    /// Forgets the data of the daemon that was left.
    func reset()
    /// A live event of the daemon (`{"type": ..., ...}`).
    func handle(event: [String: Any])
}

public extension ExtensionStore {
    func handle(event: [String: Any]) {}
}

/// The extension stores of the app, one per extension.
@MainActor
public final class ExtensionStores {
    public static let shared = ExtensionStores()

    private var stores: [any ExtensionStore] = []
    private weak var core: FondationStoreViewModel?
    private var coreBase: URL?

    public init() {}

    /// Adds a store; a second store for the same extension is ignored.
    public func register(_ s: any ExtensionStore) {
        guard !stores.contains(where: { type(of: $0).extensionId == type(of: s).extensionId }) else { return }
        stores.append(s)
        if let core { s.attach(core) }
    }

    public func store<T: ExtensionStore>(_: T.Type) -> T? {
        stores.first { $0 is T } as? T
    }

    public var extensionIds: [String] { stores.map { type(of: $0).extensionId } }

    /// Attaches every store to `core`. A new core, or the same core on another daemon, resets them.
    public func attach(_ core: FondationStoreViewModel) {
        let changed = self.core !== core || coreBase != core.baseURL
        guard changed else { return }
        let hadCore = self.core != nil
        self.core = core
        coreBase = core.baseURL
        for s in stores {
            if hadCore { s.reset() }
            s.attach(core)
        }
    }

    /// Call when the core switched daemon (`reconnect(to:)`): every store forgets its data.
    public func environmentChanged() {
        guard let core else { return }
        coreBase = core.baseURL
        for s in stores {
            s.reset()
            s.attach(core)
        }
    }

    /// Hands a live event to the stores whose extension is enabled.
    public func fanOut(event: [String: Any], catalog: ExtensionCatalog) {
        for s in stores where catalog.isEnabled(type(of: s).extensionId) {
            s.handle(event: event)
        }
    }
}
