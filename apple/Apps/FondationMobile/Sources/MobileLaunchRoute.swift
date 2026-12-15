import FondationKit
import SwiftUI
import UIKit

// Écran d'ouverture de l'app (style app Claude) : au lancement à froid, et au retour après plus de
// 10 minutes en arrière-plan, l'app ouvre directement « New chat » sur le dernier projet utilisé
// (ou « Just chat »), avec la liste des chats un retour en arrière plus loin (la liste reste la racine
// de la pile, donc liens profonds, notifications, Live Activities, Handoff et raccourcis gardent la main).
// Réglage Settings > General > « Open on launch » : New chat (défaut) / Last chat / Chat list.

enum MobileOpenOnLaunch: String, CaseIterable {
    case newChat = "new-chat", lastChat = "last-chat", chatList = "chat-list"

    static let key = "fondation.mobile.openOnLaunch"

    var label: String {
        switch self {
        case .newChat: "New chat"
        case .lastChat: "Last chat"
        case .chatList: "Chat list"
        }
    }

    var hint: String {
        switch self {
        case .newChat: "Start on a new chat in your last project."
        case .lastChat: "Reopen the chat you were in."
        case .chatList: "Start on the list of chats."
        }
    }

    static var current: MobileOpenOnLaunch {
        let d = UserDefaults.standard
        // Test hook : FONDATION_OPEN_ON_LAUNCH=new-chat|last-chat|chat-list prime sur le réglage.
        let raw = d.string(forKey: "FONDATION_OPEN_ON_LAUNCH") ?? ProcessInfo.processInfo.environment["FONDATION_OPEN_ON_LAUNCH"]
            ?? d.string(forKey: key)
        return raw.flatMap(MobileOpenOnLaunch.init(rawValue:)) ?? .newChat
    }
}

@MainActor
enum MobileLaunchRoute {
    /// Retour d'arrière-plan au-delà de ce délai : même écran qu'un lancement à froid.
    static let resetAfter: TimeInterval = 10 * 60

    private static let kindKey = "fondation.mobile.lastRoute.kind"      // thread | draft | list
    private static let threadKey = "fondation.mobile.lastRoute.thread"
    private static let draftProjectKey = "fondation.mobile.lastRoute.draftProject" // "" = Just chat
    private static let lastProjectKey = "fondation.mobile.lastProjectId"           // "" = Just chat

    /// Route ouverte par l'app elle-même (lancement ou retour) : un lien entrant qui pousse un écran
    /// la remplace au lieu de s'empiler dessus.
    private(set) static var autoPath: [MobileRoute]?
    private static var backgroundedAt: Date?
    private static var pathAtBackground: [MobileRoute]?

    /// Pile initiale, fixée avant la première image (pas de flash de la liste).
    static func initialPath() -> [MobileRoute] {
        guard !debugHooksOwnLaunch, hasEnvironment else { return [] }
        let p = launchPath(restoring: restoreTrigger != nil)
        autoPath = p.isEmpty ? nil : p
        return p
    }

    /// Première ouverture sans aucune machine : la liste garde son invitation à se connecter.
    private static var hasEnvironment: Bool {
        !MobileEnvironmentStore.shared.saved.isEmpty || UserDefaults.standard.string(forKey: "FONDATION_DAEMON_URL") != nil
    }

    /// Les hooks de test qui choisissent déjà l'écran (FONDATION_THREAD, FONDATION_TAB, FONDATION_SCREEN,
    /// FONDATION_A11Y_DUMP) gardent la liste comme racine nue, sauf si FONDATION_OPEN_ON_LAUNCH est posé.
    private static var debugHooksOwnLaunch: Bool {
        let d = UserDefaults.standard, env = ProcessInfo.processInfo.environment
        if d.string(forKey: "FONDATION_OPEN_ON_LAUNCH") != nil || env["FONDATION_OPEN_ON_LAUNCH"] != nil { return false }
        return ["FONDATION_THREAD", "FONDATION_TAB", "FONDATION_SCREEN", "FONDATION_A11Y_DUMP"].contains {
            d.object(forKey: $0) != nil || env[$0] != nil
        }
    }

    /// The previous run crashed or was killed in the foreground (LaunchSession): this launch reopens
    /// the chat that was on screen, whatever « Open on launch » says. Read first in the App's init.
    static let relaunchedAfterCrash = LaunchSession.shared.beginRun()

    /// This cold launch puts the last chat back where it was read (ThreadScrollRestore): after a crash or a
    /// kill, or shortly (`resetAfter`) after going to the background, when iOS evicted the app from memory
    /// (a warm return within that delay keeps its screen too). nil: a normal launch, threads open at their end.
    static let restoreTrigger = ThreadScrollRestore.trigger(uncleanExit: relaunchedAfterCrash,
                                                            lastCleanEnd: LaunchSession.shared.lastCleanEnd(),
                                                            window: resetAfter)

    /// Écran d'ouverture selon le réglage et la dernière route connue. `restoring` : lancement à froid après un
    /// crash, un kill ou une éviction (`restoreTrigger`), le dernier chat revient à sa position de lecture.
    static func launchPath(restoring: Bool = false) -> [MobileRoute] {
        let d = UserDefaults.standard
        let kind = d.string(forKey: kindKey)
        // Un brouillon non envoyé revient toujours, quel que soit le réglage.
        if kind == "draft" {
            let pid = projectId(d.string(forKey: draftProjectKey))
            if MobilePendingTasks.shared.draftText(projectId: pid)?.isEmpty == false { return [.draft(pid)] }
        }
        switch restoring ? .lastChat : MobileOpenOnLaunch.current {
        case .chatList:
            return []
        case .lastChat:
            if kind == "thread", let t = d.string(forKey: threadKey), !t.isEmpty {
                // Reading position of that chat comes back with it (only after a crash, kill or eviction).
                if restoring { ThreadScrollPositions.shared.arm(threadId: t) }
                return [.thread(t)]
            }
            if kind == "draft" { return [.draft(projectId(d.string(forKey: draftProjectKey)))] }
            return []
        case .newChat:
            return [.draft(newChatProjectId)]
        }
    }

    /// Dernier projet utilisé sur cet appareil (réglage « Use last project »), sinon « Just chat ».
    static var newChatProjectId: String? {
        let d = UserDefaults.standard
        guard d.object(forKey: "fondation.mobile.useLastProject") as? Bool ?? true else { return nil }
        return projectId(d.string(forKey: lastProjectKey))
    }

    private static func projectId(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return raw
    }

    /// Mémorise l'écran courant de la pile Chats (appelé à chaque changement de pile).
    static func record(path: [MobileRoute], store: FondationStoreViewModel) {
        if let auto = autoPath, auto != path { autoPath = nil }
        let d = UserDefaults.standard
        switch path.last {
        case .thread(let id)?:
            d.set("thread", forKey: kindKey)
            d.set(id, forKey: threadKey)
            if let pid = store.shell?.activeThreads.first(where: { $0.id == id })?.projectId { d.set(pid, forKey: lastProjectKey) }
        case .draft(let pid)?:
            d.set("draft", forKey: kindKey)
            d.set(pid ?? "", forKey: draftProjectKey)
            d.set(pid ?? "", forKey: lastProjectKey)
        case nil:
            d.set("list", forKey: kindKey)
        default:
            break // écrans annexes : la dernière route de chat reste la référence
        }
    }

    /// Le projet choisi dans la pastille de l'écran New chat devient le dernier projet utilisé.
    static func recordProject(_ pid: String?) {
        let d = UserDefaults.standard
        d.set(pid ?? "", forKey: lastProjectKey)
        if d.string(forKey: kindKey) == "draft" { d.set(pid ?? "", forKey: draftProjectKey) }
    }

    /// Pousse une route venue de l'extérieur : remplace la route automatique au lieu de s'empiler dessus.
    static func push(_ route: MobileRoute, onto path: inout [MobileRoute]) {
        if let auto = autoPath, auto == path { path = [route]; autoPath = nil } else { path.append(route) }
    }

    static func didEnterBackground(path: [MobileRoute]) {
        backgroundedAt = Date()
        pathAtBackground = path
    }

    /// Retour au premier plan : au-delà de 10 minutes, l'écran d'ouverture remplace la pile, sauf si un
    /// lien entrant l'a déjà changée, si l'utilisateur est sur un brouillon, ou en mode « Last chat ».
    static func resumePath(current: [MobileRoute]) -> [MobileRoute]? {
        defer { backgroundedAt = nil; pathAtBackground = nil }
        guard let since = backgroundedAt, Date().timeIntervalSince(since) > resetAfter,
              current == pathAtBackground, MobileOpenOnLaunch.current != .lastChat else { return nil }
        if case .draft? = current.last { return nil }
        let p = launchPath()
        guard p != current else { return nil }
        autoPath = p.isEmpty ? nil : p
        return p
    }
}

/// Settings > General : « Open on launch ».
struct MobileOpenOnLaunchSection: View {
    @AppStorage(MobileOpenOnLaunch.key) private var raw = MobileOpenOnLaunch.newChat.rawValue

    var body: some View {
        MSSection("Open on launch", footer: "After more than 10 minutes away, Fondation also returns to this screen.") {
            MSChoiceGroup(options: MobileOpenOnLaunch.allCases.map { ($0.rawValue, $0.label, $0.hint) },
                          selection: raw) { raw = $0 }
        }
    }
}

/// Suit la pile Chats (dernière route) et le retour d'arrière-plan (écran d'ouverture après 10 minutes).
struct MobileLaunchRouteTracker: ViewModifier {
    let store: FondationStoreViewModel
    @Binding var path: [MobileRoute]
    @Binding var tab: MobileTab
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            // `initial`: the opening screen itself is recorded. Before, a launch on New chat left the
            // previous route in place, so an unsent draft typed there did not come back next launch.
            .onChange(of: path, initial: true) { _, p in MobileLaunchRoute.record(path: p, store: store) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { MobileLaunchRoute.didEnterBackground(path: path) }
                if phase == .active, let p = MobileLaunchRoute.resumePath(current: path) { tab = .chats; path = p }
            }
    }
}
