import FondationKit
import SwiftUI

// [ios-screens] Écrans poussés de la pile Chats qui reprennent les routes (apps/mobile/src/Stack.tsx) :
// ThreadTerminal, ThreadReview, ThreadLocalPreview, AddProject*, NotFound.
// Un seul cas `.screen` dans MobileRoute (MobileNativeRoot.swift) ; tout le reste vit ici.

enum MobileScreensRoute: Hashable {
    case terminal(threadId: String, terminalId: String?)
    case review(threadId: String)
    case localPreview(url: String)
    case addProject
    case addProjectMove(threadId: String)
    case addProjectMoved(threadId: String)
    /// ThreadWorkspaceFolder ("Change project folder" / "Choose a workspace folder").
    case workspaceFolder(threadId: String, changeProject: Bool)
    case browser(tabId: String?)
    case environments
    case device(deviceId: String)
    case notFound(String)
    /// ThreadPullRequests (feuille "Linked pull requests").
    case threadPullRequests(threadId: String)
    /// NewTaskEnvironment ("new/draft/environment").
    case environmentPicker
    /// ThreadAgents (feuille "Agents").
    case threadAgents(threadId: String)
    /// ThreadGuestShare (feuille "Share with guest").
    case guestShare(threadId: String)
    /// Catalogue de composants : BrandMark non compact.
    case brandMark
    /// NewTaskRepositories (dépôts du worktree d'un projet multi-dépôts).
    case repositories(projectId: String)
    /// [threads-A] McpAppFullscreen (environmentId, threadId, itemId).
    case mcpApp(environmentId: String, threadId: String, itemId: String)
    /// [bots] List of the bots (MobileBotsList.swift); `newBot` opens the New bot sheet over it.
    case bots(newBot: Bool = false)
    /// [bots] Page of a bot, on one of its four tabs (MobileBotPage.swift).
    case bot(id: String, tab: MobileBotTab = .conversation)
    /// [automations] List of the automations and an automation's page (MobileAutomations.swift).
    case automations
    case automation(id: String)
    /// Health (MobileHealthScreen.swift), pushed from the heart button of the chats list header.
    case health
    /// Usage limits (MobileUsageRing.swift), pushed from the usage ring of the chats list header.
    case usage
    /// Screen of a declarative extension (MobileExtensionSurfaces.swift), listed by its manifest.
    case extensionSurface(SurfaceDescriptor)

    /// Écrans présentés en feuille (les feuilles Git sont dans MobileThreadGit.swift).
    var isSheet: Bool {
        switch self {
        case .threadPullRequests, .threadAgents, .guestShare, .repositories: return true
        default: return false
        }
    }
}

extension Notification.Name {
    /// object: MobileScreensRoute. Pousse l'écran dans la pile Chats.
    static let mobileScreensPush = Notification.Name("fondation.mobile.screens.push")
    /// object: MobileScreensRoute. Remplace l'écran du haut (StackActions.replace).
    static let mobileScreensReplace = Notification.Name("fondation.mobile.screens.replace")
}

enum MobileScreens {
    static func push(_ route: MobileScreensRoute) {
        NotificationCenter.default.post(name: .mobileScreensPush, object: route)
    }

    static func replace(_ route: MobileScreensRoute) {
        NotificationCenter.default.post(name: .mobileScreensReplace, object: route)
    }

    /// Route de débogage FONDATION_SCREEN (preuves robot) : terminal | review | preview:<url> | addproject | missing.
    static func debugRoute(threadId: String?) -> MobileScreensRoute? {
        let raw = UserDefaults.standard.string(forKey: "FONDATION_SCREEN") ?? ProcessInfo.processInfo.environment["FONDATION_SCREEN"]
        guard let raw, !raw.isEmpty else { return nil }
        let tid = threadId ?? ""
        switch raw {
        case "terminal": return .terminal(threadId: tid, terminalId: nil)
        case "review": return .review(threadId: tid)
        case "addproject": return .addProject
        case "addproject-move": return .addProjectMove(threadId: tid)
        case "missing": return .notFound("fondation://unknown/route")
        case "browser": return .browser(tabId: nil)
        case "environments": return .environments
        case "environment-picker": return .environmentPicker
        case "thread-prs": return .threadPullRequests(threadId: tid)
        case "thread-agents": return .threadAgents(threadId: tid)
        case "guest-share": return .guestShare(threadId: tid)
        case "brandmark": return .brandMark
        case "repositories": return .repositories(projectId: UserDefaults.standard.string(forKey: "FONDATION_PROJECT") ?? "")
        case "bots": return .bots()
        case "health": return .health
        case "pair": return nil // pairing sheet over the home screen (MobilePairingHost)
        case "usage": return .usage
        case "bots-new": return .bots(newBot: true)
        case "automations": return .automations
        case "workspace-folder": return .workspaceFolder(threadId: tid, changeProject: false)
        case "project-folder": return .workspaceFolder(threadId: tid, changeProject: true)
        default:
            if raw.hasPrefix("preview:") { return .localPreview(url: String(raw.dropFirst(8))) }
            if raw.hasPrefix("device:") { return .device(deviceId: String(raw.dropFirst(7))) }
            // [bots] bot:<id> or bot:<id>/<today|conversation|screen|journal|settings>.
            if raw.hasPrefix("bot:") {
                let p = String(raw.dropFirst(4)).split(separator: "/", maxSplits: 1).map(String.init)
                return .bot(id: p.first ?? "", tab: p.count > 1 ? MobileBotTab(rawValue: p[1]) ?? .conversation : .conversation)
            }
            if raw.hasPrefix("automation:") { return .automation(id: String(raw.dropFirst(11))) }
            // [threads-A] mcp-app:<env>/<thread>/<item> ; a missing part stays empty.
            if raw.hasPrefix("mcp-app:") {
                let p = String(raw.dropFirst(8)).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                return .mcpApp(environmentId: p.count > 0 ? p[0] : "", threadId: p.count > 1 ? p[1] : "", itemId: p.count > 2 ? p[2] : "")
            }
            return .notFound(raw)
        }
    }
}

struct MobileScreensDestination: View {
    @Bindable var store: FondationStoreViewModel
    let route: MobileScreensRoute
    let onReturnHome: () -> Void

    var body: some View {
        switch route {
        case .terminal(let tid, let term):
            MobileScreensTerminalScreen(store: store, threadId: tid, initialTerminalId: term)
        case .review(let tid):
            MobileScreensReviewScreen(store: store, threadId: tid)
        case .localPreview(let url):
            MobileScreensLocalPreview(url: url, daemon: store.baseURL,
                                      envName: (store.isConnected ? store.shell?.environment.name : nil)
                                          ?? MobileEnvironmentStore.shared.saved.first { $0.url == store.baseURL.absoluteString }?.label
                                          ?? "this environment",
                                      connected: store.isConnected)
        case .addProject:
            MobileScreensAddProject(store: store)
        case .addProjectMove(let tid):
            MobileScreensAddProject(store: store, handoffThreadId: tid)
        case .addProjectMoved(let tid):
            MobileScreensThreadMovedScreen(store: store, threadId: tid)
        case .workspaceFolder(let tid, let change):
            MobileScreensAddProjectLocal(store: store, workspaceThreadId: tid, changeProject: change)
        case .environments:
            MobileEnvironmentsScreen(store: store)
        case .browser(let tab):
            MobileScreensBrowserScreen(store: store, initialTabId: tab)
        case .device(let id):
            MobileScreensDeviceScreen(store: store, deviceId: id)
        case .notFound(let raw):
            #if DEBUG
            if raw.hasPrefix(MobileSheetTitleProbe.prefix) {
                MobileSheetTitleProbe(store: store, name: String(raw.dropFirst(MobileSheetTitleProbe.prefix.count)))
            } else {
                MobileScreensNotFound(onReturnHome: onReturnHome)
            }
            #else
            MobileScreensNotFound(onReturnHome: onReturnHome)
            #endif
        case .threadPullRequests(let tid):
            MobileScreensThreadPullRequestsSheet(store: store, threadId: tid)
        case .environmentPicker:
            MobileScreensEnvironmentPicker(store: store)
        case .guestShare(let tid):
            MobileScreensGuestShareSheet(store: store, threadId: tid)
        case .brandMark:
            MobileScreensBrandMarkCatalog()
        case .repositories(let pid):
            MobileScreensRepositoriesPicker(store: store, projectId: pid)
        case .mcpApp(let env, let tid, let item):
            MobileThreadAMcpAppRouteScreen(store: store, environmentId: env, threadId: tid, itemId: item)
        case .bots(let newBot):
            MobileBotsList(store: store, opensNewBot: newBot)
        case .bot(let id, let tab):
            MobileBotPage(store: store, botId: id, initialTab: tab)
        case .automations:
            MobileAutomationsList(store: store)
        case .automation(let id):
            MobileAutomationPage(store: store, automationId: id)
        case .health:
            MobileHealthScreen(store: store)
        case .usage:
            MobileUsagePage(store: store)
        case .extensionSurface(let surface):
            MobileExtensionSurfaceScreen(store: store, surface: surface)
        case .threadAgents(let tid):
            MobileThreadBAgentsSheet(store: store, threadId: tid) { cid in // [threads-B] ThreadAgentsSheet
                onReturnHome(); MobileSubagents.open(cid, store: store, embedded: true)
            }
        }
    }
}

// MARK: - NotFound (Stack.tsx:916, NotFoundScreen + RouteErrorScreen 568, 943-951)

struct MobileScreensNotFound: View {
    let onReturnHome: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("Route not found")
                    .textFont(30, weight: .bold)
                    .foregroundStyle(MStyle.fg)
                    .textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                Button(action: onReturnHome) {
                    Text("Return home")
                        .textFont(16, weight: .bold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20).padding(.vertical, 14)
                        .background(MStyle.primary, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 24).padding(.vertical, 32)
            .frame(maxWidth: .infinity)
            .containerRelativeFrame(.vertical)
        }
        .background(MStyle.screen.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct MobileScreensSheetItem: Identifiable {
    let route: MobileScreensRoute
    var id: String { String(describing: route) }
}

extension View {
    /// Liquid Glass sur iOS 26, matériau fin avant.
    @ViewBuilder
    func mobileScreensGlass<S: Shape>(_ shape: S, interactive: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
    }
}

/// Après "Add project and move" : le fil est dans son nouveau projet.
struct MobileScreensThreadMovedScreen: View {
    @Bindable var store: FondationStoreViewModel
    let threadId: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        let t = store.shell?.activeThreads.first { $0.id == threadId }
        let project = store.shell?.projects.first { $0.id == t?.projectId }
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle").glyphFont(34).foregroundStyle(MStyle.emerald)
            Text(t?.title ?? "Chat").textFont(18, weight: .bold).foregroundStyle(MStyle.fg)
            Text("Moved to \(project?.name ?? "the new project")").textFont(14).foregroundStyle(MStyle.muted)
            Button("Back to chat") { dismiss() }.buttonStyle(.bordered).padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MStyle.screen.ignoresSafeArea())
    }
}
