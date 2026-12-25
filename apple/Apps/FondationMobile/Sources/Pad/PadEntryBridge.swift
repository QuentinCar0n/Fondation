import FondationKit
import SwiftUI

// Points d'entrée externes du shell iPad (push, liens de fil, routes d'écran, deep links) traduits
// en intentions `PadEntry`. Même traduction que MobileNativeRoot, sans la logique de pile :
// le modèle décide de l'onglet et de la sélection.

struct PadEntryBridge: ViewModifier {
    let nav: PadNavigationModel
    @Bindable var store: FondationStoreViewModel
    /// Routes `isSheet` (feuilles Git, etc.) : restent des feuilles de `PadRoot`.
    @Binding var screenSheet: MobileScreensRoute?
    /// Feuilles de la palette (« Open automation » d'une tâche planifiée).
    @Binding var paletteSheet: MobilePaletteSheet?
    /// Closes every sheet of the root: what a link, a notification or a shortcut opens is in front (#3).
    let closeSheets: () -> Void
    @AppStorage("fondation.mobile.hiddenTabs") private var hiddenTabsRaw = ""

    func body(content: Content) -> some View {
        content
            // [ios-screens] Routes de MobileScreensRouter.swift (push, replace, projet ajouté).
            .onReceive(NotificationCenter.default.publisher(for: .mobileScreensPush)) { n in
                guard let r = n.object as? MobileScreensRoute else { return }
                if r.isSheet { screenSheet = r } else { closeSheets(); nav.route(.screen(r)) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .mobileScreensReplace)) { n in
                guard let r = n.object as? MobileScreensRoute else { return }
                nav.route(.replaceScreen(r, root: n.userInfo?["root"] as? Bool == true))
            }
            .onReceive(NotificationCenter.default.publisher(for: .mobileScreensProjectAdded)) { n in
                closeSheets()
                nav.route(.draft(projectId: n.object as? String))
            }
            // [threads-B2] lien de fil "Open thread".
            .onReceive(NotificationCenter.default.publisher(for: .mobileB2PushThread)) { n in
                if let id = n.object as? String { closeSheets(); nav.route(.openThread(id)) }
            }
            // [ios-misc] Linked threads d'une issue.
            .onReceive(NotificationCenter.default.publisher(for: .mobileOpenThreadFromIssue)) { n in
                if let id = n.object as? String { nav.route(.openThread(id)) }
            }
            // Fork, brouillon devenu fil : `instant` = premier envoi.
            .onReceive(NotificationCenter.default.publisher(for: .mobileReplaceThread)) { n in
                guard let id = n.object as? String else { return }
                nav.route(.replaceTop(threadId: id, instant: n.userInfo?["instant"] as? Bool == true))
            }
            // Fil inconnu du démon : ThreadUnavailableScreen "Thread not found".
            .onReceive(NotificationCenter.default.publisher(for: .fondationThreadNotFound)) { n in
                if let id = n.object as? String { nav.route(.threadNotFound(id)) }
            }
            // [ios-pr] agents PR : brouillon prérempli, rien n'est envoyé. Le composer cible consomme
            // le texte par `nav.takePendingInsert`.
            .onReceive(NotificationCenter.default.publisher(for: .mobilePRStartThread)) { n in
                guard let pid = n.userInfo?["projectId"] as? String, let text = n.userInfo?["text"] as? String else { return }
                let tid = n.userInfo?["threadId"] as? String
                Task { @MainActor in
                    // usePullRequestThreads.ts : un fil qui ne s'ouvre pas donne l'alerte "Couldn't open a thread".
                    if let tid, let failure = await MobileThreadPRLinks.threadOpenFailure(store: store, threadId: tid) {
                        MobileThreadPRLinks.alert("Couldn't open a chat", failure)
                        return
                    }
                    nav.route(.prStartThread(projectId: pid, threadId: tid, text: text))
                }
            }
            // use-open-thread-pull-requests.ts : pastille PR d'une ligne de fil.
            .onReceive(NotificationCenter.default.publisher(for: .mobileOpenThreadPR)) { n in
                guard let number = n.userInfo?["number"] as? UInt64 else { return }
                MobileThreadPRLinks.openPullRequest(store: store, number: number, projectId: n.userInfo?["projectId"] as? String) { pr in
                    closeSheets()
                    MobilePRRouter.shared.pending = pr
                    nav.setTab(.pullRequests, hiddenTabsRaw: hiddenTabsRaw)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: MobileScreensIPadEvents.openSettingsName)) { _ in
                nav.route(.openSettings)
            }
            // [ios-thread] "Open automation" (scheduledSettings), [ios-parity2] raccourci « New task », widget Usage.
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("fondation.command"))) { n in
                switch n.object as? String {
                case "scheduledSettings": paletteSheet = .settings("Scheduled tasks")
                case "compose": closeSheets(); nav.route(.compose)
                // The draft a take in progress writes to (Action button, Live Activity).
                case "dictationDraft":
                    guard let key = MSGlobalVoice.shared.ownerKey else { return }
                    closeSheets()
                    nav.route(.dictationDraft(key: key, homeProjectId: PadChatsTab.homeProjectId(filter: nav.chatsProjectFilter)))
                case "usage": nav.setTab(.usage, hiddenTabsRaw: hiddenTabsRaw)
                default: break
                }
            }
            .onOpenURL { url in
                if MobileAppShortcuts.open(url) { return } // [ios-parity2] widgets et raccourcis de l'icône
                // [w4] Prompt-links : brouillon prérempli depuis un lien (jamais envoyé seul).
                if let r = W4PromptLinks.parse(url) {
                    Task {
                        await W4PromptLinks.open(r, store: store,
                                                 openDraft: { pid in nav.route(.draft(projectId: pid)) },
                                                 clone: { nav.route(.replaceScreen(.addProject, root: true)) })
                    }
                    return
                }
                // [threads-B1] partage entrant : l'accueil de Chats montre « Choose project » (PadChatsTab).
                if MobileThreadB1ShareInbox.shared.handle(url: url) { nav.route(.compose) }
            }
    }
}
