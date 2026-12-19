import Foundation

// Mac Settings pages (plan 2026-12-19-extensions-phases-1-5, task 3.5). Ids are the app's
// `SettingsPage` raw values, destinations its `SettingsDestination` raw values, so deep links,
// `FONDATION_SETTINGS_PAGE` and saved state keep working. The app still draws each page (a
// `switch` on the id); the registry says which ones show, so an extension's page goes away with
// its extension (Jumpspace today).

public extension SettingsPageDescriptor {
    private static func mac(_ id: String, _ symbol: String, _ destination: String, _ order: Int,
                            extensionId: String? = nil) -> SettingsPageDescriptor {
        SettingsPageDescriptor(id: id, title: id, symbol: symbol, destination: destination,
                               extensionId: extensionId, platforms: [.macos], order: order)
    }

    /// Every Mac Settings page, in the app's `SettingsPage` order.
    static let macCore: [SettingsPageDescriptor] = [
        mac("General", "gearshape", "general", 0),
        mac("Appearance", "paintbrush", "general", 1),
        mac("Chat", "bubble.left.and.text.bubble.right", "general", 2),
        mac("Diffs & pull requests", "plusminus.circle", "sourceControl", 3),
        mac("Keybindings", "keyboard", "general", 4),
        mac("Voice", "mic", "general", 5),
        mac("SnapShots", "camera", "browserDevices", 6),
        mac("Providers", "sparkles", "agents", 7),
        mac("Accounts", "person.2", "agents", 8),
        mac("Tools", "puzzlepiece.extension", "agents", 9),
        mac("Threads", "text.bubble", "agents", 10),
        mac("Browser", "globe", "browserDevices", 11),
        mac("Devices", "iphone", "browserDevices", 12),
        mac("Scheduled tasks", "clock", "automations", 13),
        mac("Projects", "folder", "projects", 14),
        mac("Source control & issues", "arrow.branch", "sourceControl", 15),
        mac("Worktrees", "square.on.square", "sourceControl", 16),
        mac("Environments", "dot.radiowaves.left.and.right", "account", 17),
        mac("Fondation Connect", "person.crop.circle", "account", 18),
        mac("Sharing & access", "lock", "account", 19),
        mac("Maintenance", "internaldrive", "data", 20),
        mac("Labs", "flask", "about", 21),
        mac("About", "info.circle", "about", 22),
        mac("Archive", "tablecells", "projects", 23),
        mac("Customize", "slider.horizontal.3", "agents", 24),
        mac("Connectors", "link", "agents", 25),
        mac("Memory", "externaldrive.badge.icloud", "agents", 26),
        mac("Secrets", "key", "account", 27),
        mac("Notifications", "bell", "notifications", 28),
        mac("Bots", "desktopcomputer", "automations", 29),
        mac("Extensions", "puzzlepiece.extension", "extensions", 30),
        // The Jumpspace extension's page (`contributes.settings_page` in its manifest).
        mac("Jumpspace", "display", "extensions", 31, extensionId: KnownExtension.jumpspace),
    ]
}

public extension ContributionRegistry {
    /// Registers the Mac Settings pages (idempotent).
    func registerMacCoreSettingsPages() {
        for p in SettingsPageDescriptor.macCore { registerIfNeeded(settingsPage: p) }
    }

    /// Whether the Mac Settings page `id` shows now (core page, or its extension is enabled).
    /// An id the registry does not know shows (a page added to the app before its descriptor).
    func showsSettingsPage(_ id: String, catalog: ExtensionCatalog?) -> Bool {
        registerMacCoreSettingsPages()
        guard settingsPage(id: id) != nil else { return true }
        return settingsPages(.macos, catalog: catalog).contains { $0.id == id }
    }
}
