import AppKit
import FondationKit
import SwiftUI

/// A bots request for the main window: from the menu bar, Settings, File > New Bot… or the
/// sidebar. Held until a main window's `BotsSheetHost` takes it, so it also works when the
/// request has to open a new main window first.
enum BotsRoute: Equatable {
    case newBot
    case permissions
    case openBot(String)
    /// A bot's page on one of its tabs (Today, Screen, Journal, Settings), from the menus.
    case openBotTab(String, BotTab)
}

@MainActor @Observable
final class BotsRouter {
    static let shared = BotsRouter()
    /// Scene id of the app's main `WindowGroup`.
    static let mainWindowId = "main"
    private(set) var pending: BotsRoute?

    private init() {}

    /// Called by the main window that handles it; later callers get nil.
    func take() -> BotsRoute? {
        defer { pending = nil }
        return pending
    }

    /// Brings a main window forward (opening one when none is left) and leaves `route` for it.
    /// `openWindow` comes from the caller's environment.
    func request(_ route: BotsRoute?, openWindow: OpenWindowAction) {
        pending = route
        NSApp.activate()
        if let w = Self.mainWindow() {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: Self.mainWindowId)
        }
    }

    /// An open main window (not a Surface pop-out or Settings): SwiftUI names its windows after
    /// the scene id. The key window first, then a visible or minimized one; a closed window that
    /// AppKit still lists does not count.
    static func mainWindow() -> NSWindow? {
        let mains = NSApp.windows.filter { $0.identifier?.rawValue.hasPrefix(mainWindowId) == true }
        return mains.first(where: \.isKeyWindow) ?? mains.first { $0.isVisible || $0.isMiniaturized }
    }
}

/// Sheets of the bots flow, shown one at a time in the main window.
enum BotsSheetStep: Identifiable, Equatable {
    /// The helper's permissions; `thenNewBot`: "Continue" goes on to the New bot sheet.
    case permissions(thenNewBot: Bool)
    case newBot
    var id: String {
        switch self {
        case .permissions(let next): "permissions-\(next)"
        case .newBot: "new-bot"
        }
    }
}

/// Hosts the New bot and permissions sheets on the main window's root view and handles
/// `BotsRouter` requests. Before the first bot, the permissions sheet comes first when the helper
/// reports a missing permission or does not answer. Starts the helper once a bot exists.
struct BotsSheetHost: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    let openBot: (String, BotTab?) -> Void
    @State private var step: BotsSheetStep?
    @State private var router = BotsRouter.shared

    func body(content: Content) -> some View {
        content
            .sheet(item: $step) { s in
                switch s {
                case .permissions(true):
                    // [BOT-8] Missing permissions are step 0 of the New bot sheet.
                    NewBotSheet(store: store, startsWithPermissions: true) { bot in
                        step = nil
                        openBot(bot.id, nil)
                    } onCancel: { step = nil }
                case .permissions(false):
                    BotPermissionsSheet(store: store, continueTitle: "Done") {
                        step = nil
                    } onCancel: { step = nil }
                case .newBot:
                    NewBotSheet(store: store) { bot in
                        step = nil
                        openBot(bot.id, nil)
                    } onCancel: { step = nil }
                }
            }
            .onChange(of: router.pending, initial: true) { _, _ in
                guard let route = router.take() else { return }
                switch route {
                case .newBot: Task { await beginNewBot() }
                case .permissions: if step == nil { step = .permissions(thenNewBot: false) }
                case .openBot(let id): openBot(id, nil)
                case .openBotTab(let id, let tab): openBot(id, tab)
                }
            }
            .onChange(of: store.bots.isEmpty, initial: true) { _, empty in
                if !empty { ComputerHelperLauncher.launchIfBundled() }
            }
            .task {
                // Captures: FONDATION_BOTS_SHEET=new|permissions|first.
                guard let which = ProcessInfo.processInfo.environment["FONDATION_BOTS_SHEET"] else { return }
                try? await Task.sleep(for: .seconds(2))
                switch which {
                case "new": step = .newBot
                case "permissions": step = .permissions(thenNewBot: true)
                case "first": await beginNewBot()
                default: break
                }
            }
    }

    private func beginNewBot() async {
        guard step == nil else { return }
        // The first bot needs the helper: start it now rather than at its first action.
        ComputerHelperLauncher.launchIfBundled()
        if store.bots.isEmpty, BotPermissionRow.needsSetup(await store.botHelperStatus()) {
            step = .permissions(thenNewBot: true)
        } else {
            step = .newBot
        }
    }
}

extension View {
    func botsSheetHost(store: FondationStoreViewModel, openBot: @escaping (String, BotTab?) -> Void) -> some View {
        modifier(BotsSheetHost(store: store, openBot: openBot))
    }
}

extension BotMode {
    /// One line under the mode picker (New bot sheet and the bot's Settings tab).
    var settingsDetail: String {
        switch self {
        case .supervised: "Every action that changes something waits for your OK."
        case .auto: "Acts alone inside its allowed apps and folders, asks for anything else."
        case .fullAccess: "Acts without asking, even outside its lists. Turns started by a webhook still ask."
        case .unknown: ""
        }
    }

    /// Short labels shown in the mode picker's menu.
    static let pickerDetails: [String: String] = [
        BotMode.supervised.wire: "Asks for your OK before each action",
        BotMode.auto.wire: "Acts alone in its allowed apps and folders",
        BotMode.fullAccess.wire: "Acts without asking",
    ]

    /// Confirmation shown before a bot gets Full access, at creation or later.
    static func fullAccessTitle(_ name: String) -> String { "Give \(name) full access?" }
    static let fullAccessMessage = "It acts without asking, even outside its allowed apps and folders. Turns started by a webhook still ask."
    static let fullAccessButton = "Give full access"
}

// `NewBotSheet` itself (two steps, then the channels): NewBotSheetView.swift.
