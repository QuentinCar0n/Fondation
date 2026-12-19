import FondationKit
import SwiftUI
import UIKit

// Écran d'ouverture de l'app (style app Claude) : la racine de la pile Chats est l'accueil (nouveau chat
// sur le dernier projet utilisé, ou « Just chat »), la liste des chats s'ouvre en page plein écran
// par-dessus (bouton menu, MobileHome.swift). [NAV-7] On iPhone the list is now the root and the home
// opens over it (MobileNativeRoot.swift); `chatsOpen` false means the home is shown.
// Au lancement à froid, et au retour après plus de 10 minutes en arrière-plan :
// réglage Settings > General > « Open on launch » : New chat (défaut, accueil) / Last chat (dernier fil,
// ou l'accueil) / Chat list (liste des chats ouverte). Liens profonds, notifications, Live Activities,
// Handoff et raccourcis poussent leur écran par-dessus l'accueil.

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

    private static let kindKey = "fondation.mobile.lastRoute.kind"      // thread | draft (accueil) | list (liste des chats ouverte)
    private static let threadKey = "fondation.mobile.lastRoute.thread"
    private static let draftProjectKey = "fondation.mobile.lastRoute.draftProject" // "" = Just chat
    private static let lastProjectKey = "fondation.mobile.lastProjectId"           // "" = Just chat

    /// Route ouverte par l'app elle-même (lancement ou retour) : un lien entrant qui pousse un écran
    /// la remplace au lieu de s'empiler dessus.
    private(set) static var autoPath: [MobileRoute]?
    private static var backgroundedAt: Date?
    private static var pathAtBackground: [MobileRoute]?

    /// Routes the app put on the stack by itself (opening screen, return after 10 minutes, a chat started
    /// on one of them): no row was tapped, so they open with the standard push instead of the zoom.
    /// A zoom whose source never existed (the list had not been drawn yet) left the screen without its
    /// back swipe: only the back button returned to the list. A route leaves this set when it leaves
    /// the stack, so tapping it again in the list zooms as usual.
    private static var pushedWithoutSource: Set<MobileRoute> = []

    /// Zoom of a Chats route (MobileRoute.zoomID), nil for a route the app opened by itself.
    static func zoomID(for route: MobileRoute) -> MobileZoomID? {
        pushedWithoutSource.contains(route) ? nil : route.zoomID
    }

    /// The draft `old` becomes the thread `new` in place: the thread keeps the draft's transition.
    static func inheritTransition(from old: MobileRoute, to new: MobileRoute) {
        if pushedWithoutSource.contains(old) { pushedWithoutSource.insert(new) }
    }

    /// Pile initiale, fixée avant la première image (pas de flash de la liste).
    /// Computed once: SwiftUI may evaluate the `@State` initial value again when the root view is rebuilt,
    /// and that must not mark the routes as app-opened again nor reset `autoPath`.
    static func initialPath() -> [MobileRoute] {
        if let launched { return launched }
        guard !debugHooksOwnLaunch, hasEnvironment else { launched = []; return [] }
        // The test hook names the screen: an XCUITest relaunch kills the app first, which reads as a
        // crash and would otherwise reopen the last chat over the screen the test asked for.
        let p = launchPath(restoring: restoreTrigger != nil && !openOnLaunchForced)
        autoPath = p.isEmpty ? nil : p
        pushedWithoutSource = Set(p)
        launched = p
        return p
    }
    private static var launched: [MobileRoute]?

    /// Première ouverture sans aucune machine : la liste garde son invitation à se connecter.
    private static var hasEnvironment: Bool {
        !MobileEnvironmentStore.shared.saved.isEmpty || UserDefaults.standard.string(forKey: "FONDATION_DAEMON_URL") != nil
    }

    /// Les hooks de test qui choisissent déjà l'écran (FONDATION_THREAD, FONDATION_TAB, FONDATION_SCREEN,
    /// FONDATION_A11Y_DUMP) gardent la liste comme racine nue, sauf si FONDATION_OPEN_ON_LAUNCH est posé.
    private static var openOnLaunchForced: Bool {
        UserDefaults.standard.string(forKey: "FONDATION_OPEN_ON_LAUNCH") != nil
            || ProcessInfo.processInfo.environment["FONDATION_OPEN_ON_LAUNCH"] != nil
    }

    private static var debugHooksOwnLaunch: Bool {
        let d = UserDefaults.standard, env = ProcessInfo.processInfo.environment
        if openOnLaunchForced { return false }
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

    /// Pile d'ouverture selon le réglage et la dernière route connue : vide = l'accueil. `restoring` :
    /// lancement à froid après un crash, un kill ou une éviction, le dernier chat revient à sa position.
    static func launchPath(restoring: Bool = false) -> [MobileRoute] {
        let d = UserDefaults.standard
        guard restoring || MobileOpenOnLaunch.current == .lastChat, !hasUnsentDraft,
              d.string(forKey: kindKey) == "thread", let t = d.string(forKey: threadKey), !t.isEmpty else { return [] }
        if restoring { ThreadScrollPositions.shared.arm(threadId: t) }
        return [.thread(t)]
    }

    /// Un brouillon non envoyé revient toujours sur l'accueil, quel que soit le réglage.
    private static var hasUnsentDraft: Bool {
        let d = UserDefaults.standard
        guard d.string(forKey: kindKey) == "draft" else { return false }
        return MobilePendingTasks.shared.draftText(projectId: projectId(d.string(forKey: draftProjectKey)))?.isEmpty == false
    }

    /// Projet du brouillon de l'accueil au lancement : celui du brouillon non envoyé, sinon le dernier projet.
    static var homeProjectId: String? {
        if hasUnsentDraft { return projectId(UserDefaults.standard.string(forKey: draftProjectKey)) }
        return newChatProjectId
    }

    /// Liste des chats ouverte au lancement : réglage « Chat list », « Last chat » quand le dernier écran
    /// était la liste, ou première ouverture sans machine (la liste garde son invitation à se connecter).
    static func initialChatsOpen(path: [MobileRoute]) -> Bool {
        guard path.isEmpty, !debugHooksOwnLaunch else { return false }
        if !hasEnvironment { return true }
        guard !hasUnsentDraft else { return false }
        switch MobileOpenOnLaunch.current {
        case .chatList: return true
        case .lastChat: return UserDefaults.standard.string(forKey: kindKey) == "list"
        case .newChat: return false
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

    /// Mémorise l'écran courant de la pile Chats (appelé à chaque changement de pile ou de la liste des chats).
    static func record(path: [MobileRoute], chatsOpen: Bool, homeProjectId: String?, store: FondationStoreViewModel) {
        if let auto = autoPath, auto != path { autoPath = nil }
        pushedWithoutSource.formIntersection(path)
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
        case nil where chatsOpen:
            d.set("list", forKey: kindKey)
        case nil:
            // L'accueil est le brouillon d'un nouveau chat : son texte revient au prochain lancement.
            if d.string(forKey: kindKey) != "draft" { d.set(homeProjectId ?? "", forKey: draftProjectKey) }
            d.set("draft", forKey: kindKey)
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

    /// A thread with a turn running or waiting for the user (approval, question): a return goes back to it.
    /// Reads the last known state, the one the user left (the shell refreshes after the return).
    static func isLive(_ threadId: String, store: FondationStoreViewModel) -> Bool {
        guard let t = store.shell?.activeThreads.first(where: { $0.id == threadId }) else { return false }
        return t.runState.isWorking || t.runState.isAwaitingInput || t.pendingApprovals > 0 || (t.queuedTurns ?? 0) > 0
    }

    static func didEnterBackground(path: [MobileRoute]) {
        backgroundedAt = Date()
        pathAtBackground = path
    }

    /// Retour au premier plan : au-delà de 10 minutes, l'écran d'ouverture remplace la pile, sauf si un
    /// lien entrant l'a déjà changée, si l'utilisateur est sur l'accueil ou un brouillon, ou en mode « Last chat ».
    /// The open thread always stays when `isLive` says it is working or waits for the user, whatever the setting.
    static func resumeState(current: [MobileRoute], isLive: (String) -> Bool) -> (path: [MobileRoute], chatsOpen: Bool)? {
        defer { backgroundedAt = nil; pathAtBackground = nil }
        guard let since = backgroundedAt, Date().timeIntervalSince(since) > resetAfter,
              current == pathAtBackground, MobileOpenOnLaunch.current != .lastChat, !current.isEmpty else { return nil }
        if case .draft? = current.last { return nil }
        if case .thread(let id)? = current.last, isLive(id) { return nil }
        autoPath = nil
        return ([], MobileOpenOnLaunch.current == .chatList)
    }
}

/// Settings > General : « Open on launch ».
struct MobileOpenOnLaunchSection: View {
    @AppStorage(MobileOpenOnLaunch.key) private var raw = MobileOpenOnLaunch.newChat.rawValue

    var body: some View {
        MSSection("Open on launch", footer: "After more than 10 minutes away, Fondation also returns to this screen, unless the chat you had open is still working or needs you.") {
            MSChoiceGroup(options: MobileOpenOnLaunch.allCases.map { ($0.rawValue, $0.label, $0.hint) },
                          selection: raw) { raw = $0 }
        }
    }
}

/// Suit la pile Chats et la liste plein écran (dernière route) et le retour d'arrière-plan (écran d'ouverture après 10 minutes).
struct MobileLaunchRouteTracker: ViewModifier {
    let store: FondationStoreViewModel
    @Binding var path: [MobileRoute]
    @Binding var tab: MobileTab
    @Binding var chatsOpen: Bool
    let homeProjectId: String?
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            // `initial`: the opening screen itself is recorded, so an unsent draft typed there comes back.
            .onChange(of: path, initial: true) { _, p in
                MobileLaunchRoute.record(path: p, chatsOpen: chatsOpen, homeProjectId: homeProjectId, store: store)
            }
            .onChange(of: chatsOpen) { _, open in
                MobileLaunchRoute.record(path: path, chatsOpen: open, homeProjectId: homeProjectId, store: store)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { MobileLaunchRoute.didEnterBackground(path: path) }
                if phase == .active, let r = MobileLaunchRoute.resumeState(current: path, isLive: { MobileLaunchRoute.isLive($0, store: store) }) {
                    tab = .chats; path = r.path; chatsOpen = r.chatsOpen
                }
            }
    }
}
