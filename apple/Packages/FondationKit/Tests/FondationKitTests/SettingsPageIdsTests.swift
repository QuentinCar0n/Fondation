import Testing
@testable import FondationKit

/// Plan task 3.5: Mac Settings page ids, symbols and destinations stay those of the app's enums;
/// the Jumpspace page follows its extension.
@MainActor
struct SettingsPageIdsTests {
    @Test func settingsPageIdsAndSymbolsAreStable() {
        let table: [(String, String, String)] = [
            ("General", "gearshape", "general"), ("Appearance", "paintbrush", "general"),
            ("Chat", "bubble.left.and.text.bubble.right", "general"), ("Diffs & pull requests", "plusminus.circle", "sourceControl"),
            ("Keybindings", "keyboard", "general"), ("Voice", "mic", "general"), ("SnapShots", "camera", "browserDevices"),
            ("Providers", "sparkles", "agents"), ("Accounts", "person.2", "agents"), ("Tools", "puzzlepiece.extension", "agents"),
            ("Threads", "text.bubble", "agents"), ("Browser", "globe", "browserDevices"), ("Devices", "iphone", "browserDevices"),
            ("Scheduled tasks", "clock", "automations"), ("Projects", "folder", "projects"),
            ("Source control & issues", "arrow.branch", "sourceControl"), ("Worktrees", "square.on.square", "sourceControl"),
            ("Environments", "dot.radiowaves.left.and.right", "account"), ("Fondation Connect", "person.crop.circle", "account"),
            ("Sharing & access", "lock", "account"), ("Maintenance", "internaldrive", "data"), ("Labs", "flask", "about"),
            ("About", "info.circle", "about"), ("Archive", "tablecells", "projects"), ("Customize", "slider.horizontal.3", "agents"),
            ("Connectors", "link", "agents"), ("Memory", "externaldrive.badge.icloud", "agents"), ("Secrets", "key", "account"),
            ("Notifications", "bell", "notifications"), ("Bots", "desktopcomputer", "automations"),
            ("Extensions", "puzzlepiece.extension", "extensions"), ("Jumpspace", "display", "extensions"),
        ]
        let r = ContributionRegistry()
        r.registerMacCoreSettingsPages()
        let pages = r.settingsPages(.macos, catalog: ExtensionCatalog(sample: [], legacy: true))
        #expect(pages.map(\.id) == table.map(\.0))
        #expect(pages.map(\.symbol) == table.map(\.1))
        #expect(pages.map(\.destination) == table.map(\.2))
        #expect(r.settingsPages(.ios, catalog: nil).isEmpty)
    }

    @Test func jumpspacePageFollowsItsExtension() {
        let r = ContributionRegistry()
        let on = ExtensionCatalog(sample: [ExtensionInfo(id: KnownExtension.jumpspace, name: "Jumpspace", enabled: true)])
        let off = ExtensionCatalog(sample: [ExtensionInfo(id: KnownExtension.jumpspace, name: "Jumpspace", enabled: false)])
        #expect(r.showsSettingsPage("Jumpspace", catalog: on))
        #expect(!r.showsSettingsPage("Jumpspace", catalog: off))
        #expect(r.showsSettingsPage("Extensions", catalog: off))
        #expect(r.showsSettingsPage("Not a page yet", catalog: off))
    }
}
