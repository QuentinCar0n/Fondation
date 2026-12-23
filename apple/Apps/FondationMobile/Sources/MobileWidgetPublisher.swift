import FondationKit
import FondationWidgetCore
import SwiftUI
import UIKit
import WidgetKit

// [ios-parity2] Côté app des widgets :
// - agents : fils actifs de l'environnement (en cours, en attente d'approbation ou de réponse, finis ou en échec
//   depuis moins de 10 minutes), republiés à chaque changement de la coque ;
// - limites : GET /api/usage/limits au plus toutes les 5 minutes ;
// - raccourcis de l'icône : « New task » et les 3 derniers fils ouverts.
// Sans groupe d'apps accordé (build signé avec scripts/local/ios-min.entitlements), rien n'est écrit : le widget
// garde ses états vides. Les raccourcis, eux, ne dépendent d'aucun droit.

@MainActor
final class MobileWidgetPublisher {
    static let shared = MobileWidgetPublisher()
    private var lastLimits: Date = .distantPast
    private var limits: FondationWidgetSnapshot.Usage?

    /// Agents à partir de la coque du démon.
    func agents(_ store: FondationStoreViewModel, now: Date = .now) -> FondationWidgetSnapshot.Agents {
        let env = store.shell?.environment.name ?? ""
        guard let shell = store.shell else {
            let hasEnvironment = UserDefaults.standard.string(forKey: "FONDATION_DAEMON_URL") != nil || store.isConnected
            return .init(state: hasEnvironment ? "unavailable" : "signedOut", environment: env.isEmpty ? "your environment" : env,
                         updatedAt: now, rows: [])
        }
        let recent = Int64((now.timeIntervalSince1970 - FondationWidgetText.agentsStaleAfter) * 1000)
        let rows: [FondationWidgetSnapshot.AgentRow] = shell.activeThreads.compactMap { t in
            guard t.isSideChat != true else { return nil }
            let phase: String
            if t.pendingRequestKind == "user_input" || t.runState.isAwaitingInput && t.pendingApprovals == 0 {
                phase = "waiting_for_input"
            } else if t.pendingApprovals > 0 || t.pendingRequestKind != nil {
                phase = "waiting_for_approval"
            } else if t.runState.isWorking {
                phase = "running"
            } else if t.runState.kind == "failed", t.updatedAtMs >= recent {
                phase = "failed"
            } else if t.runState.kind == "completed", t.updatedAtMs >= recent {
                phase = "completed"
            } else {
                return nil
            }
            return .init(threadId: t.id, title: t.title.isEmpty ? "Chat" : t.title, phase: phase)
        }
        return .init(state: "snapshot", environment: env, updatedAt: now, rows: rows)
    }

    func publish(_ store: FondationStoreViewModel) {
        let snap = FondationWidgetSnapshot(usage: limits, agents: agents(store))
        if FondationWidgetStore.write(snap) { WidgetCenter.shared.reloadAllTimelines() }
        MobileAppShortcuts.refresh(store)
    }

    /// Limites relues au plus toutes les 5 minutes (`force` au retour au premier plan après expiration).
    func refreshLimits(_ store: FondationStoreViewModel) async {
        guard Date().timeIntervalSince(lastLimits) >= 5 * 60 else { return }
        lastLimits = .now
        guard let (d, r) = try? await DaemonClient.shared.data(from: store.baseURL.appendingPathComponent("api/usage/limits")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let report = try? JSONDecoder().decode(WidgetLimitsReport.self, from: d) else { return }
        limits = Self.usage(report.pools)
        publish(store)
    }

    static func usage(_ pools: [MobileScreensLimitPool]) -> FondationWidgetSnapshot.Usage {
        let observed = pools.flatMap { $0.accounts.map { Date(timeIntervalSince1970: Double($0.observedAtMs) / 1000) } }
        let providers = pools.filter { ["claude", "claudeAgent", "codex"].contains($0.driver) }.map { pool in
            var order: [String] = []
            var byId: [String: [(MobileScreensLimitAccount, MobileScreensLimitWindow)]] = [:]
            for acc in pool.accounts {
                for w in acc.windows {
                    if byId[w.id] == nil { order.append(w.id) }
                    byId[w.id, default: []].append((acc, w))
                }
            }
            let windows: [FondationWidgetSnapshot.Window] = order.compactMap { id in
                guard let members = byId[id], let first = members.first?.1 else { return nil }
                let mean = members.map { Double($0.1.remaining) }.reduce(0, +) / Double(members.count)
                let reset = members.compactMap { $0.1.resetsAtMs }.min().map { Date(timeIntervalSince1970: Double($0) / 1000) }
                return .init(id: id, label: first.label, remaining: Int(mean.rounded()), resetsAt: reset,
                             accounts: members.map { .init(name: fondationWidgetAccountName(label: $0.0.label, email: $0.0.email),
                                                           remaining: $0.1.remaining) })
            }
            return FondationWidgetSnapshot.Provider(name: pool.label, driver: pool.driver == "codex" ? "codex" : "claudeAgent",
                                                    accountCount: pool.accounts.count, windows: windows)
        }
        return .init(checkedAt: observed.min(), providers: providers)
    }

    private struct WidgetLimitsReport: Decodable { let pools: [MobileScreensLimitPool] }
}

/// Raccourcis de l'icône : « New task » puis les fils récents.
enum MobileAppShortcuts {
    static let recentsKey = "fondation.mobile.shortcuts.recentThreads"
    static let maxRecent = 3

    /// Fil ouvert : en tête de la liste des récents.
    static func noteOpened(_ threadId: String) {
        var ids = UserDefaults.standard.stringArray(forKey: recentsKey) ?? []
        ids.removeAll { $0 == threadId }
        ids.insert(threadId, at: 0)
        UserDefaults.standard.set(Array(ids.prefix(maxRecent)), forKey: recentsKey)
    }

    @MainActor static func refresh(_ store: FondationStoreViewModel) {
        let all = (store.shell?.activeThreads ?? []) + store.settledThreads
        let recents = (UserDefaults.standard.stringArray(forKey: recentsKey) ?? []).compactMap { id in all.first { $0.id == id } }
        var items = [UIApplicationShortcutItem(type: "new-task", localizedTitle: "New chat", localizedSubtitle: nil,
                                               icon: UIApplicationShortcutIcon(systemImageName: "square.and.pencil"),
                                               userInfo: ["href": "fondation://new" as NSString])]
        for t in recents.prefix(maxRecent) {
            let title = t.title.trimmingCharacters(in: .whitespacesAndNewlines)
            // Un fil sans titre s'appelle « Thread ».
            items.append(UIApplicationShortcutItem(type: "thread:\(t.id)", localizedTitle: title.isEmpty ? "Chat" : title,
                                                   localizedSubtitle: nil,
                                                   icon: UIApplicationShortcutIcon(systemImageName: "bubble.left"),
                                                   userInfo: ["href": "fondation://thread/\(t.id)" as NSString]))
        }
        if UIApplication.shared.shortcutItems?.map(\.type) != items.map(\.type)
            || UIApplication.shared.shortcutItems?.map(\.localizedTitle) != items.map(\.localizedTitle) {
            UIApplication.shared.shortcutItems = items
        }
    }

    /// Seules « New task » et les liens de fil sont suivis.
    @MainActor static func perform(_ item: UIApplicationShortcutItem) {
        guard let href = item.userInfo?["href"] as? String, let url = URL(string: href) else { return }
        _ = open(url)
    }

    /// Liens fondation://new, fondation://thread/<id>, fondation://usage, fondation://widgets, fondation://dictation,
    /// and the action links of docs/help/shortcuts.md (ShortcutLink): with an option, they run through
    /// MobileShortcutHost like the App Intents.
    @MainActor static func open(_ url: URL) -> Bool {
        guard url.scheme == "fondation" else { return false }
        if let link = ShortcutLink(url: url), MobileShortcutHost.shared.handles(link) {
            MobileShortcutHost.shared.open(link)
            return true
        }
        switch url.host {
        case "new":
            // Prompt links (`prompt`, `repo`, `pr`) go to W4PromptLinks, which says the text came from a link.
            guard ShortcutLink(url: url) != nil else { return false }
            NotificationCenter.default.post(name: Notification.Name("fondation.command"), object: "compose")
            return true
        case "usage":
            NotificationCenter.default.post(name: Notification.Name("fondation.command"), object: "usage")
            return true
        case "widgets":
            // Custom widgets: fondation://widgets[/onboarding|/gallery|/<widget id>] (MobileCustomWidgets.swift).
            NotificationCenter.default.post(name: CustomWidgetNotifications.open, object: url.path)
            return true
        case "dictation":
            // Tap on the dictation Live Activity (#19): the draft being dictated, or Saved dictations.
            MSDictationLaunch.open(url)
            return true
        case "thread":
            guard let id = MarkdownThreadLinks.threadId(of: url) else { return false }
            NotificationCenter.default.post(name: .mobileB2PushThread, object: id)
            return true
        default:
            return false
        }
    }
}

/// Délégué d'app : raccourci choisi à froid (options de connexion de la scène) ou à chaud.
final class MobileShortcutAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let item = options.shortcutItem { MobileShortcutSceneDelegate.pending = item }
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = MobileShortcutSceneDelegate.self
        return config
    }
}

final class MobileShortcutSceneDelegate: NSObject, UIWindowSceneDelegate {
    @MainActor static var pending: UIApplicationShortcutItem?

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        MainActor.assumeIsolated { MobileAppShortcuts.perform(shortcutItem) }
        completionHandler(true)
    }
}

extension View {
    /// Publie les widgets et les raccourcis ; suit les fils ouverts ; ouvre les liens des widgets.
    func mobileWidgetPublisher(store: FondationStoreViewModel) -> some View {
        modifier(MobileWidgetPublisherModifier(store: store))
    }
}

private struct MobileWidgetPublisherModifier: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .modifier(MobileWidgetsHost(store: store)) // "Make your own widgets": sheets, sync, onboarding
            .modifier(MobileShortcutsRunner(store: store)) // Siri, Shortcuts, Action button, controls, links (#3)
            .onChange(of: store.shell?.activeThreads) { MobileWidgetPublisher.shared.publish(store) }
            .onChange(of: store.selectedThreadId) { _, id in
                if let id { MobileAppShortcuts.noteOpened(id); MobileAppShortcuts.refresh(store) }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { MobileWidgetPublisher.shared.publish(store) }
                if phase == .active { Task { await MobileWidgetPublisher.shared.refreshLimits(store) } }
            }
            .task(id: store.baseURL) {
                MobileWidgetPublisher.shared.publish(store)
                await MobileWidgetPublisher.shared.refreshLimits(store)
                // Raccourci choisi à froid : appliqué une fois la pile prête.
                try? await Task.sleep(for: .milliseconds(800))
                if let item = MobileShortcutSceneDelegate.pending {
                    MobileShortcutSceneDelegate.pending = nil
                    MobileAppShortcuts.perform(item)
                }
            }
    }
}
