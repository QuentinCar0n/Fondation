import FondationKit
import Observation

/// Jumpspace's state beside the core store: the last `/api/desktop/status` of the connected
/// daemon. Forgotten when the daemon changes; not reloaded while the extension is disabled.
@MainActor
@Observable
public final class JumpspaceStore: ExtensionStore {
    public static let shared = JumpspaceStore()
    public static let extensionId = KnownExtension.jumpspace

    public private(set) weak var core: FondationStoreViewModel?
    public private(set) var status: DesktopStatus?

    public init() {}

    public func attach(_ core: FondationStoreViewModel) {
        if self.core !== core { self.core = core }
    }

    public func reset() { status = nil }

    /// Reads the status again. Skipped (and cleared) while the catalog says the extension is off.
    @discardableResult
    public func reload(catalog: ExtensionCatalog = .shared) async -> DesktopStatus? {
        guard catalog.isEnabled(Self.extensionId) else { status = nil; return nil }
        guard let core else { return nil }
        let s = await core.desktopStatus()
        if self.core === core { status = s }
        return s
    }
}
