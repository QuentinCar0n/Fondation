import Foundation

// Main pages (plan 2026-12-19-extensions-phases-1-5, task 3.6): the pages that replace the chat
// column (Mac `MainPage`, iOS `MobilePage`). Ids are the apps' former enum raw values, so saved
// state and launch arguments keep working. The apps still draw each page (a `switch` on the id);
// the registry says which ones show, so an extension's page goes away with its extension.

public extension MainPageDescriptor {
    static let macPullRequests = MainPageDescriptor(id: "pullRequests", title: "Pull requests", symbol: "arrow.triangle.pull", platforms: [.macos], order: 0)
    static let macIssues = MainPageDescriptor(id: "issues", title: "Issues", symbol: "exclamationmark.circle", platforms: [.macos], order: 1)
    static let macUsage = MainPageDescriptor(id: "usage", title: "Usage", symbol: "chart.bar", platforms: [.macos], order: 2)
    static let macWorkflows = MainPageDescriptor(id: "workflows", title: "Workflows", symbol: "flowchart", platforms: [.macos], order: 3)
    static let macHealth = MainPageDescriptor(id: "health", title: "Health", symbol: "heart.text.square", platforms: [.macos], order: 4)
    static let macBot = MainPageDescriptor(id: "bot", title: "Bot", symbol: "desktopcomputer", platforms: [.macos], order: 5)
    /// The Automations extension's page (`contributes.main_page` id `automations` in its manifest).
    static let macAutomation = MainPageDescriptor(id: "automation", title: "Automations", symbol: "clock",
                                                  extensionId: KnownExtension.automations, platforms: [.macos], order: 6)

    static let mobileSettings = MainPageDescriptor(id: "settings", title: "Settings", symbol: "gearshape", platforms: [.ios, .ipados], order: 0)
    static let mobilePullRequests = MainPageDescriptor(id: "pullRequests", title: "Pull requests", symbol: "arrow.triangle.pull", platforms: [.ios, .ipados], order: 1)
    static let mobileIssues = MainPageDescriptor(id: "issues", title: "Issues", symbol: "exclamationmark.circle", platforms: [.ios, .ipados], order: 2)
    static let mobileUsage = MainPageDescriptor(id: "usage", title: "Usage", symbol: "chart.bar", platforms: [.ios, .ipados], order: 3)

    static let macCore: [MainPageDescriptor] = [.macPullRequests, .macIssues, .macUsage, .macWorkflows, .macHealth, .macBot, .macAutomation]
    static let mobileCore: [MainPageDescriptor] = [.mobileSettings, .mobilePullRequests, .mobileIssues, .mobileUsage]
}

public extension ContributionRegistry {
    /// Registers the main pages of `platform`'s app (idempotent). Mac and iOS pages share ids
    /// (`usage`...), so one registry holds one platform's pages.
    func registerCoreMainPages(_ platform: UIPlatform) {
        for p in platform == .macos ? MainPageDescriptor.macCore : MainPageDescriptor.mobileCore {
            registerIfNeeded(mainPage: p)
        }
    }

    /// Whether the main page `id` shows now (core page, or its extension is enabled).
    func showsMainPage(_ id: String, _ platform: UIPlatform, catalog: ExtensionCatalog?) -> Bool {
        registerCoreMainPages(platform)
        return mainPages(platform, catalog: catalog).contains { $0.id == id }
    }
}
