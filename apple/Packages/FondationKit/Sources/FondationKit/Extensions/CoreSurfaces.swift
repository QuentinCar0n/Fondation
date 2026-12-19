import Foundation

// Core side panel surfaces (plan 2026-12-19, tasks 3.3 and 3.4). Their `id`s are persisted
// (saved panel tabs, pop-out windows, `FONDATION_SURFACE`, shortcuts): never change one.

// MARK: Mac right panel

public extension SurfaceDescriptor {
    // `order` is the Mac display order: Changes, Files, Terminal, Preview, then the advanced ones.
    static let browser = SurfaceDescriptor(id: "browser", title: "Browser", shortcutLetter: "R", t3Icon: "earth",
                                           sfSymbol: "globe", platforms: [.macos], order: 3)
    static let terminal = SurfaceDescriptor(id: "terminal", title: "Terminal", shortcutLetter: "T", t3Icon: "squareTerminal",
                                            sfSymbol: "terminal", platforms: [.macos], order: 2)
    static let files = SurfaceDescriptor(id: "files", title: "Files", shortcutLetter: "F", t3Icon: "files",
                                         sfSymbol: "doc.on.doc", platforms: [.macos], order: 1)
    static let diff = SurfaceDescriptor(id: "diff", title: "Diff", shortcutLetter: "D", t3Icon: "fileDiff",
                                        sfSymbol: "doc.text", platforms: [.macos], order: 0)
    static let pullRequest = SurfaceDescriptor(id: "pr", title: "Pull request", shortcutLetter: "P", t3Icon: "pullRequests",
                                               sfSymbol: "arrow.triangle.pull", platforms: [.macos], order: 4)
    static let linkedItems = SurfaceDescriptor(id: "linked", title: "Linked items", shortcutLetter: "L", t3Icon: "link2",
                                               sfSymbol: "link", platforms: [.macos], order: 5)
    static let device = SurfaceDescriptor(id: "mdevice", title: "Device", shortcutLetter: "M", t3Icon: "smartphone",
                                          sfSymbol: "iphone", platforms: [.macos], order: 6)
    static let sideChat = SurfaceDescriptor(id: "sidechat", title: "Side chat", shortcutLetter: "S", t3Icon: "messages",
                                            sfSymbol: "bubble.left.and.bubble.right", platforms: [.macos], order: 7)
    // Not "A": ⌥⌘A belongs to Theme: Select. Browser is "R" because ⌥⌘B toggles the right panel.
    static let subagents = SurfaceDescriptor(id: "agents", title: "Subagents", shortcutLetter: "G", t3Icon: "bot",
                                             sfSymbol: "person.2", platforms: [.macos], order: 8)

    /// The Mac core surfaces in declaration order (the former `RightSurface` cases).
    static let macCore: [SurfaceDescriptor] = [.browser, .terminal, .files, .diff, .pullRequest, .linkedItems, .device, .sideChat, .subagents]
}

public extension ContributionRegistry {
    /// Registers the Mac right panel's core surfaces (idempotent). The app draws them itself.
    func registerMacCoreSurfaces() {
        for s in SurfaceDescriptor.macCore { registerIfNeeded(surface: s) }
    }
}

// MARK: iOS and iPadOS panel

public extension SurfaceDescriptor {
    // `title` is the label of the surface list ("Add panel surface"); `order` the iOS display order.
    static let mobileDiff = SurfaceDescriptor(id: "diff", title: "Diff", t3Icon: "fileDiff", sfSymbol: "doc.text",
                                              platforms: [.ios, .ipados], order: 0)
    static let mobileFiles = SurfaceDescriptor(id: "files", title: "Files", t3Icon: "files", sfSymbol: "doc.on.doc",
                                               platforms: [.ios, .ipados], order: 1)
    static let mobileTerminal = SurfaceDescriptor(id: "terminal", title: "Terminal", t3Icon: "squareTerminal", sfSymbol: "terminal",
                                                  platforms: [.ios, .ipados], order: 2)
    static let mobileBrowser = SurfaceDescriptor(id: "browser", title: "Browser", t3Icon: "globe", sfSymbol: "globe",
                                                 platforms: [.ios, .ipados], order: 3)
    static let mobilePR = SurfaceDescriptor(id: "pr", title: "Pull request", t3Icon: "gitPullRequest", sfSymbol: "arrow.triangle.pull",
                                            platforms: [.ios, .ipados], order: 4)
    static let mobileDevices = SurfaceDescriptor(id: "devices", title: "Devices", t3Icon: "smartphone", sfSymbol: "iphone",
                                                 platforms: [.ios, .ipados], order: 5)
    static let mobileSideChat = SurfaceDescriptor(id: "sideChat", title: "Side chat", t3Icon: "messages", sfSymbol: "bubble.left.and.bubble.right",
                                                  platforms: [.ios, .ipados], order: 6)

    /// The iOS core surfaces in the former `MobileSurface` case order.
    static let mobileCore: [SurfaceDescriptor] = [.mobileDiff, .mobileFiles, .mobileTerminal, .mobilePR, .mobileBrowser, .mobileDevices, .mobileSideChat]
}

public extension ContributionRegistry {
    /// Registers the iOS panel's core surfaces (idempotent). The app draws them itself.
    func registerMobileCoreSurfaces() {
        for s in SurfaceDescriptor.mobileCore { registerIfNeeded(surface: s) }
    }
}
