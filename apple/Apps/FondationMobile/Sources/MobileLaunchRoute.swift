import FondationKit
import SwiftUI
import UIKit

// Opening screen of the app. On iPhone the root of the Chats stack is the new chat screen (home redesign,
// 2026-12-19), with the recent chats above its composer; the full list (`.chatsList`) is pushed from its
// account button. At a cold launch, and on return after more than 10 minutes in the background:
// Settings > General > « Open on launch »: New chat (default) / Chats list / Last chat (the last thread,
// else the new chat). An unsent new chat draft always comes back on the new chat screen. Deep links,
// notifications, Live Activities, Handoff and shortcuts push their screen over the root.

enum MobileOpenOnLaunch: String, CaseIterable {
    /// `chatList` opens the full list over the new chat.
    case newChat = "new-chat", lastChat = "last-chat", chatList = "chat-list"

    /// The choices Settings shows.
    static let shown: [MobileOpenOnLaunch] = [.newChat, .chatList, .lastChat]

    static let key = "fondation.mobile.openOnLaunch"

    var label: String {
        switch self {
        case .newChat: "New chat"
        case .chatList: "Chats list"
        case .lastChat: "Last chat"
        }
    }

    var hint: String {
        switch self {
        case .newChat: "Start on a new chat, your recent chats above it."
        case .chatList: "Start on the list of your chats and projects."
        case .lastChat: "Reopen the chat you were in."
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
    /// The draft a dictation was writing to at that time.
    private static var dictatedAtBackground: String?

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

    /// A route the app pushes by itself (the chat a root new chat just started): standard push, no zoom.
    static func markOpenedWithoutSource(_ route: MobileRoute) { pushedWithoutSource.insert(route) }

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
        let list: [MobileRoute] = MobileOpenOnLaunch.current == .chatList ? [.chatsList] : []
        // An unsent draft stays on the root new chat screen (its project is `homeProjectId`), under the list if asked.
        if hasUnsentDraft { return list }
        guard restoring || MobileOpenOnLaunch.current == .lastChat,
              d.string(forKey: kindKey) == "thread", let t = d.string(forKey: threadKey), !t.isEmpty else { return list }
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
    /// The new chat being dictated comes first: rebuilt under a chat of another project, the home came back without
    /// the words said since (#18).
    static var homeProjectId: String? {
        let voice = MSGlobalVoice.shared
        if let owner = voice.ownerKey, isDictated(owner, phase: MobileDictation.shared.session.phase, waiting: Set(voice.pending.keys)) {
            return MobileVoiceKey.projectId(ofDraft: owner)
        }
        if hasUnsentDraft { return projectId(UserDefaults.standard.string(forKey: draftProjectKey)) }
        return newChatProjectId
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
    /// `homeIsRoot`: kept for the iPad call; the empty stack is the new chat screen on iPhone and iPad.
    static func record(path: [MobileRoute], homeIsRoot: Bool = false, homeProjectId: String?, store: FondationStoreViewModel) {
        if let auto = autoPath, auto != path { autoPath = nil }
        pushedWithoutSource.formIntersection(path)
        let d = UserDefaults.standard
        switch path.last {
        case .thread(let id)?:
            d.set("thread", forKey: kindKey)
            d.set(id, forKey: threadKey)
            if let pid = store.shell?.activeThreads.first(where: { $0.id == id })?.projectId { d.set(pid, forKey: lastProjectKey) }
        case .draft(let pid)?, .home(let pid)?:
            // The new chat draft: its text comes back at the next launch.
            d.set("draft", forKey: kindKey)
            d.set(pid ?? "", forKey: draftProjectKey)
            d.set(pid ?? "", forKey: lastProjectKey)
        case nil:
            // The root new chat draft (iPhone root, iPad detail): its text comes back at the next launch.
            if d.string(forKey: kindKey) != "draft" { d.set(homeProjectId ?? "", forKey: draftProjectKey) }
            d.set("draft", forKey: kindKey)
        case .chatsList?:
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
    /// The full list opened at launch is a page the user acts from: a page pushed from one of its rows
    /// (Health, Bots) goes on top of it. It replaced the list, so Back from Health left for the new chat
    /// (BT1). A second push of the page already on top (a double tap on a row) is dropped.
    static func push(_ route: MobileRoute, onto path: inout [MobileRoute]) {
        if let auto = autoPath, auto == path, auto != [.chatsList] {
            path = [route]; autoPath = nil
        } else if path.last != route {
            path.append(route)
        }
    }

    /// A chat opened from another one: over it (`over`), or back to it when it is already in the stack
    /// ("Open parent"). Nil: it takes the place of the top one.
    static func related(_ id: String, over: Bool, in path: [MobileRoute]) -> [MobileRoute]? {
        if let i = path.lastIndex(of: .thread(id)) { return Array(path.prefix(i + 1)) }
        return over ? path + [.thread(id)] : nil
    }

    /// A thread with a turn running or waiting for the user (approval, question): a return goes back to it.
    /// Reads the last known state, the one the user left (the shell refreshes after the return).
    static func isLive(_ threadId: String, store: FondationStoreViewModel) -> Bool {
        guard let t = store.shell?.activeThreads.first(where: { $0.id == threadId }) else { return false }
        return t.runState.isWorking || t.runState.isAwaitingInput || t.pendingApprovals > 0 || (t.queuedTurns ?? 0) > 0
    }

    /// The draft of a chat or of a new chat, nil for the other pages.
    private static func voiceKey(_ route: MobileRoute) -> String? {
        switch route {
        case .thread(let id): id
        case .draft(let pid), .home(let pid): MobileVoiceKey.draft(pid)
        case .chooseProject, .chatsList, .screen: nil
        }
    }

    /// True when `path` holds the chat of a dictation (#19): `owner`, whose take records or becomes text, `left`,
    /// whose take did when the person left, or one of `waiting`, whose dictated words are not sent yet.
    static func keepsDictation(_ path: [MobileRoute], owner: String?, phase: DictationSession.Phase, left: String?, waiting: Set<String>) -> Bool {
        let drafts = waiting.union([phase == .idle ? nil : owner, left].compactMap { $0 })
        return path.contains { route in voiceKey(route).map { drafts.contains($0) } ?? false }
    }

    /// A new chat whose take runs, or whose last words still wait for a composer.
    static func isDictated(_ owner: String, phase: DictationSession.Phase, waiting: Set<String>) -> Bool {
        owner.hasPrefix("draft:") && (phase != .idle || waiting.contains(owner))
    }

    /// The Live Activity of a take made in a new chat was tapped. `home`: project of the home's new chat.
    static func backToDictation(from path: [MobileRoute], home: String?) -> [MobileRoute] {
        let voice = MSGlobalVoice.shared, owner = voice.ownerKey
        return back(to: owner, in: path, homeShows: owner == MobileVoiceKey.draft(home) || owner.map { voice.isHeld($0) } == true)
    }

    /// `path` without the routes above the composer of `owner`. When no route holds that draft it is the home,
    /// `homeShows`, else it opens over the home, as on the iPad.
    static func back(to owner: String?, in path: [MobileRoute], homeShows: Bool) -> [MobileRoute] {
        guard let owner, owner.hasPrefix("draft:") else { return [] }
        if let i = path.lastIndex(where: { voiceKey($0) == owner }) { return Array(path[...i]) }
        return homeShows ? [] : [.draft(MobileVoiceKey.projectId(ofDraft: owner))]
    }

    static func didEnterBackground(path: [MobileRoute], at date: Date = Date()) {
        backgroundedAt = date
        pathAtBackground = path
        dictatedAtBackground = MobileDictation.shared.session.phase == .idle ? nil : MSGlobalVoice.shared.ownerKey
    }

    /// Retour au premier plan : au-delà de 10 minutes, l'écran d'ouverture remplace la pile, sauf si un
    /// lien entrant l'a déjà changée, si l'utilisateur est sur l'accueil ou un brouillon, ou en mode « Last chat ».
    /// The open thread always stays when `isLive` says it is working or waits for the user, whatever the setting.
    /// So does the chat of a dictation, also under a page opened from it (`keepsDictation`).
    static func resumeState(current: [MobileRoute], isLive: (String) -> Bool) -> [MobileRoute]? {
        defer { backgroundedAt = nil; pathAtBackground = nil; dictatedAtBackground = nil }
        guard let since = backgroundedAt, Date().timeIntervalSince(since) > resetAfter,
              current == pathAtBackground, MobileOpenOnLaunch.current != .lastChat, !current.isEmpty else { return nil }
        switch current.last { case .draft?, .home?: return nil; default: break }
        if case .thread(let id)? = current.last, isLive(id) { return nil }
        let voice = MSGlobalVoice.shared
        if keepsDictation(current, owner: voice.ownerKey, phase: MobileDictation.shared.session.phase, left: dictatedAtBackground,
                          waiting: Set(voice.pending.keys).union(DictationDraftTakes.shared.held.keys)) { return nil }
        autoPath = nil
        return []
    }
}

/// Settings > General : « Open on launch ».
struct MobileOpenOnLaunchSection: View {
    @AppStorage(MobileOpenOnLaunch.key) private var raw = MobileOpenOnLaunch.newChat.rawValue

    var body: some View {
        MSSection("Open on launch", info: "After more than 10 minutes away, Fondation also returns to this screen, unless the chat you had open is still working or needs you.") {
            MSChoiceGroup(options: MobileOpenOnLaunch.shown.map { ($0.rawValue, $0.label, $0.hint) },
                          selection: raw) { raw = $0 }
        }
    }
}

/// Suit la pile Chats et la liste plein écran (dernière route) et le retour d'arrière-plan (écran d'ouverture après 10 minutes).
struct MobileLaunchRouteTracker: ViewModifier {
    let store: FondationStoreViewModel
    @Binding var path: [MobileRoute]
    @Binding var tab: MobileTab
    let homeProjectId: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var afterSlide: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            // `initial`: the opening screen itself is recorded, so an unsent draft typed there comes back.
            .onChange(of: path, initial: true) { old, p in
                afterSlide?.cancel()
                afterSlide = nil
                guard [old, p] == [[], [.chatsList]] || [old, p] == [[.chatsList], []] else { return record(p) }
                // The slide between the new chat and the full list: a saved default makes every
                // `@AppStorage` view read its value again, and both pages have many. Once it has settled.
                afterSlide = Task {
                    try? await Task.sleep(for: .milliseconds(700))
                    if !Task.isCancelled { record(p) }
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active, let late = afterSlide { late.cancel(); afterSlide = nil; record(path) }
                if phase == .background { MobileLaunchRoute.didEnterBackground(path: path) }
                if phase == .active, let r = MobileLaunchRoute.resumeState(current: path, isLive: { MobileLaunchRoute.isLive($0, store: store) }) {
                    tab = .chats; path = r
                }
            }
    }

    private func record(_ path: [MobileRoute]) {
        MobileLaunchRoute.record(path: path, homeProjectId: homeProjectId, store: store)
    }
}
