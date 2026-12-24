import Foundation

// The core store's side of extensions (plan 2026-12-19-extensions-phases-1-5, task 3.9): the
// catalog follows the daemon the store talks to, and the extension stores receive the live
// events the core does not handle, while their extension is enabled.
extension FondationStoreViewModel {
    /// The extension stores the app ships, registered once.
    static func registerBundledExtensionStores() {
        ExtensionStores.shared.register(AutomationsStore.shared)
    }

    /// The event stream (re)subscribed: the daemon may be another one, or its extensions may have
    /// changed while the stream was away. Reloads the catalog and attaches the extension stores.
    func extensionsStreamOpened() {
        let catalog = ExtensionCatalog.shared
        // Another store (a second window on another Mac) owns the shared catalog.
        guard catalog.api == nil || catalog.api === self else { return }
        if catalog.api !== self { catalog.api = self }
        Self.registerBundledExtensionStores()
        ExtensionStores.shared.attach(self)
        Task {
            await catalog.reload()
            // Approvals that wait (launch, reconnection): extension notices (ExtensionNotices.swift).
            await ExtensionNotices.shared.reloadPending()
        }
    }

    /// The store switched daemon (`reconnect(to:)`): extension stores forget the old one's data.
    func extensionsEnvironmentChanged() {
        MainChatCenter.shared.environmentChanged(self) // #28
        guard ExtensionCatalog.shared.api === self else { return }
        ExtensionStores.shared.environmentChanged()
    }

    /// A live event the core does not handle. `extension.*` events reload the catalog; every event
    /// goes to the stores of the enabled extensions.
    func applyExtensionEvent(_ type: String, _ event: [String: Any]) {
        let catalog = ExtensionCatalog.shared
        guard catalog.api === self else { return }
        if type.hasPrefix("extension.") || type.hasPrefix("extensions.") {
            Task { await catalog.reload() }
        }
        if type == "extension.notice", let notice = ExtensionNoticeEvent.from(event) {
            ExtensionNotices.shared.apply(notice)
        }
        var ev = event
        if ev["type"] == nil { ev["type"] = type }
        ExtensionStores.shared.fanOut(event: ev, catalog: catalog)
    }
}
