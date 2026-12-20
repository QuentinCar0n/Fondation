import FondationKit
import SwiftUI
import UIKit

// [ios-screens] Vue partagée iPad iOS (features/layout) :
// - AdaptiveWorkspaceLayout.tsx : barre latérale (liste des fils) à côté du détail ; si elle ne peut pas
//   s'afficher, "The sidebar couldn't be displayed" + "Open settings" (RenderFailureView).
// - useSidebarToggle.ts : bouton du détail "Maximize content" (large) / "Hide sidebar" (moyen) / "Show sidebar".
// - WorkspaceEmptyDetail.tsx / WorkspaceListEmptyDetail.tsx : "Select a thread" + "Choose a thread from the
//   sidebar or start a new task." + "New thread" ; "Select a pull request" / "Select an issue" / "Select a
//   setting" ; sans environnement "No environments connected" + "Add environment". Barre : "New task".
// - workspace-pane-divider.tsx : séparateur réglable ("Make pane wider" / "Make pane narrower",
//   valeur "<n> points wide", pas de 24 pt), utilisé par le volet inspecteur ("Resize detail pane",
//   workspace-inspector-pane.tsx) ; "Close inspector" (AppBar.tsx).
// - WorkspaceRootScreen.tsx : titre de marque "<produit>, <onglet>" ("Fondation, Chats").

enum MobileScreensIPad {
    /// Vue partagée : iPad en largeur régulière (pas l'iPhone, même en paysage Plus/Max).
    static func split(_ sizeClass: UserInterfaceSizeClass?) -> Bool {
        UIDevice.current.userInterfaceIdiom == .pad && sizeClass == .regular
    }
    static let sidebarWidth: CGFloat = 320
}

/// Séparateur réglable (WorkspacePaneDivider) : glisser ou actions d'accessibilité de 24 pt.
struct MobileScreensPaneDivider: View {
    let label: String
    @Binding var width: CGFloat
    let range: ClosedRange<CGFloat>
    /// 1 : glisser vers la droite élargit ; -1 : glisser vers la gauche élargit (volet de droite).
    let direction: CGFloat
    @State private var dragging = false
    @State private var start: CGFloat = 0

    var body: some View {
        ZStack {
            Rectangle().fill(dragging ? MStyle.primary : MStyle.chipStrong)
                .frame(width: dragging ? 2 : 1 / UIScreen.main.scale)
        }
        .frame(width: 44)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .padding(.horizontal, -22)
        .zIndex(100)
        .gesture(DragGesture(minimumDistance: 4)
            .onChanged { g in
                if !dragging { dragging = true; start = width }
                width = min(max(start + g.translation.width * direction, range.lowerBound), range.upperBound)
            }
            .onEnded { _ in dragging = false })
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue("\(Int(width.rounded())) points wide")
        .accessibilityAdjustableAction { dir in
            switch dir {
            case .increment: resize(24)
            case .decrement: resize(-24)
            @unknown default: break
            }
        }
        .accessibilityAction(named: "Make pane wider") { resize(24) }
        .accessibilityAction(named: "Make pane narrower") { resize(-24) }
    }

    private func resize(_ d: CGFloat) {
        width = min(max(width + d, range.lowerBound), range.upperBound)
    }
}

/// Détail vide de la vue partagée (WorkspaceEmptyDetail).
struct MobileScreensWorkspaceEmptyDetail: View {
    enum Tab { case chats, pullRequests, issues, settings }
    let tab: Tab
    var onNewThread: (() -> Void)?
    var onAddConnection: (() -> Void)?
    @UIModeSetting private var uiMode // [ui-mode] simple wording: chat, not thread

    var body: some View {
        VStack {
            if let onAddConnection {
                VStack(spacing: 12) {
                    Text("No environments connected").font(.scaled(20, weight: .bold)).foregroundStyle(MStyle.fg)
                    Text("Add an environment to load projects and start coding sessions.")
                        .font(.scaled(16)).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    Button(action: onAddConnection) {
                        Label("Add computer", systemImage: "plus").font(.scaled(16, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 20).padding(.vertical, 14)
                            .background(MStyle.primary, in: Capsule())
                    }
                    .buttonStyle(.plain).padding(.top, 6)
                }
                .frame(maxWidth: 430)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "sidebar.left").font(.scaled(34)).foregroundStyle(MStyle.tertiary)
                        .accessibilityHidden(true)
                    Text(title).font(.scaled(20, weight: .bold)).foregroundStyle(MStyle.fg).multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    Text(detail).font(.scaled(16)).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    if let onNewThread, tab == .chats {
                        Button(action: onNewThread) {
                            Text("New chat").font(.scaled(16, weight: .bold)).foregroundStyle(.white)
                                .padding(.horizontal, 20).padding(.vertical, 12)
                                .background(MStyle.primary, in: Capsule())
                        }
                        .buttonStyle(.plain).padding(.top, 8)
                    }
                }
                .frame(maxWidth: 360)
            }
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // [w4] Barre de titre « Threads » au-dessus du détail vide des fils.
        .overlay(alignment: .topLeading) {
            if tab == .chats {
                Text(uiMode == .simple ? "Chats" : "Threads").font(.scaled(17, weight: .semibold)).foregroundStyle(MStyle.fg)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.leading, 64).padding(.top, 14)
            }
        }
        .background(MStyle.screen.ignoresSafeArea())
    }

    private var title: String {
        switch tab {
        case .settings: return "Select a setting"
        case .pullRequests: return "Select a pull request"
        case .issues: return "Select an issue"
        case .chats: return uiMode == .simple ? "Select a chat" : "Select a thread"
        }
    }

    private var detail: String {
        switch tab {
        case .settings: return "Choose a page from the sidebar."
        case .pullRequests: return "Choose a pull request from the sidebar to review it."
        case .issues: return "Choose an issue from the sidebar to read it."
        case .chats: return uiMode == .simple ? "Choose a chat from the sidebar or start a new one." : "Choose a thread from the sidebar or start a new task."
        }
    }
}

/// Barre latérale + détail d'un onglet à colonnes sur iPad (Chats, Pull requests / Issues, Settings). Sur iPhone, `detail` seul.
/// useSidebarToggle.ts : le bouton est un élément de l'en-tête du volet de contenu. Sur le détail vide il flotte
/// en haut à gauche ; sur un écran poussé il entre dans la barre de navigation après le bouton Back
/// (`MobileScreensSidebarToggleItem`), pour ne jamais recouvrir le titre.
struct MobileScreensIPadChatsSplit<Sidebar: View, Detail: View>: View {
    let active: Bool
    /// Un écran est poussé dans le détail : le bouton passe dans sa barre de navigation.
    var detailPushed = false
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let detail: () -> Detail
    @AppStorage("fondation.ipad.sidebarVisible") private var sidebarVisible = true

    var body: some View {
        if active {
            GeometryReader { geo in
                let wide = geo.size.width >= 1100
                HStack(spacing: 0) {
                    if sidebarVisible {
                        MobileScreensRenderGuard(title: "The sidebar couldn't be displayed",
                                                 exit: ("Open settings", { MobileScreensIPadEvents.openSettings() })) {
                            sidebar()
                        }
                        .frame(width: MobileScreensIPad.sidebarWidth)
                        .overlay(alignment: .trailing) { Rectangle().fill(MStyle.border).frame(width: 1 / UIScreen.main.scale) }
                        .transition(.move(edge: .leading))
                    }
                    detail()
                        .frame(maxWidth: .infinity)
                        .environment(\.mobileScreensSplit, MobileScreensSplitInfo(active: true, wide: wide))
                        .overlay(alignment: .topLeading) {
                            if !detailPushed {
                                MobileScreensSidebarToggleButton(wide: wide)
                                    .padding(.leading, 12).padding(.top, 2)
                            }
                        }
                }
            }
        } else {
            detail()
        }
    }
}

/// État de la vue partagée vu depuis le détail (élément d'en-tête des écrans poussés).
struct MobileScreensSplitInfo: Equatable {
    var active = false
    var wide = false
}

extension EnvironmentValues {
    @Entry var mobileScreensSplit = MobileScreensSplitInfo()
    /// Barre latérale d'un onglet à colonnes : une ligne ouvre sa page dans le détail au lieu de pousser
    /// dans la barre latérale (useOpenWorkspaceDetail.ts).
    @Entry var mobileScreensOpenDetail: MobileScreensDetailOpener? = nil
    /// [iPad] Valeur ouverte dans le détail : sa ligne (`MobileScreensDetailLink`) est surlignée.
    @Entry var mobileScreensSelectedDetail: AnyHashable? = nil
}

extension View {
    /// [iPad] Fond de ligne de liste : surlignage de sélection (accent 18 %, coins 10) et trait `.isSelected`.
    func mobileSelectedRowBackground(_ selected: Bool) -> some View {
        listRowBackground(ZStack {
            MStyle.screen
            if selected { RoundedRectangle(cornerRadius: 10).fill(MStyle.primary.opacity(0.18)).padding(.horizontal, 8) }
        })
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct MobileScreensDetailOpener {
    let open: (any Hashable) -> Void
}

/// Lien de liste : `NavigationLink(value:)` sur iPhone, ouverture dans le détail sur iPad.
struct MobileScreensDetailLink<V: Hashable, Label: View>: View {
    let value: V
    @ViewBuilder let label: () -> Label
    @Environment(\.mobileScreensOpenDetail) private var opener
    @Environment(\.mobileScreensSelectedDetail) private var selectedDetail

    var body: some View {
        let selected = selectedDetail != nil && selectedDetail == AnyHashable(value)
        Group {
            if let opener {
                Button { opener.open(value) } label: { label().contentShape(Rectangle()) }
                    .buttonStyle(.plain)
            } else {
                NavigationLink(value: value) { label() }
            }
        }
        .background { if selected { RoundedRectangle(cornerRadius: 10).fill(MStyle.primary.opacity(0.18)) } }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension NavigationPath {
    /// Remplace la pile du détail par une seule page (sélection d'une ligne de la barre latérale).
    mutating func mobileScreensReplace(with value: any Hashable) {
        self = NavigationPath()
        append(value)
    }
}

/// Bouton "Maximize content" (large) / "Hide sidebar" (moyen) / "Show sidebar" (useSidebarToggle.ts).
struct MobileScreensSidebarToggleButton: View {
    let wide: Bool
    @AppStorage("fondation.ipad.sidebarVisible") private var sidebarVisible = true

    var body: some View {
        Button { withAnimation(MobileMotion.snappy) { sidebarVisible.toggle() } } label: {
            Image(systemName: sidebarVisible && wide ? "arrow.up.left.and.arrow.down.right" : "sidebar.left")
                .font(.scaled(16, weight: .medium)).foregroundStyle(MStyle.fg)
                .frame(width: 44, height: 44)
                .mobileScreensGlass(Circle(), interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(sidebarVisible ? (wide ? "Maximize content" : "Hide sidebar") : "Show sidebar")
    }
}

/// Élément d'en-tête des écrans poussés dans le détail : le bouton de la barre latérale suit le bouton Back
/// (en-tête natif), le titre commence après lui.
struct MobileScreensSidebarToggleItem: ViewModifier {
    @Environment(\.mobileScreensSplit) private var split
    @AppStorage("fondation.ipad.sidebarVisible") private var sidebarVisible = true
    func body(content: Content) -> some View {
        if split.active {
            content.toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    // Bouton de barre natif (style de la barre, pas de .plain : la barre gère l'appui).
                    Button { withAnimation(MobileMotion.snappy) { sidebarVisible.toggle() } } label: {
                        Image(systemName: sidebarVisible && split.wide ? "arrow.up.left.and.arrow.down.right" : "sidebar.left")
                            .foregroundStyle(MStyle.fg)
                    }
                    .accessibilityLabel(sidebarVisible ? (split.wide ? "Maximize content" : "Hide sidebar") : "Show sidebar")
                }
            }
        } else {
            content
        }
    }
}

// MARK: - WorkspaceNoTabs (features/layout/workspace/WorkspaceNoTabs.tsx)

/// Sections de navigation (navigation-tab-order.ts NAVIGATION_TAB_ORDER) masquées par "fondation.mobile.hiddenTabs".
/// Le réglage Navigation tabs ne masque que PRs, Issues et Usage (OPTIONAL_NAVIGATION_ENTRIES)  ; une
/// préférence enregistrée peut aussi contenir Chats (Threads) : sans section, l'écran
/// "All sections are hidden" remplace la liste.
enum MobileScreensNavigationSections {
    static let order = ["Chats", "PRs", "Issues", "Usage"]
    static func enabled(_ hiddenRaw: String) -> [String] {
        let hidden = Set(hiddenRaw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) })
        return order.filter { !hidden.contains($0) && !(hidden.contains("Threads") && $0 == "Chats") }
    }
}

struct MobileScreensWorkspaceNoTabs: View {
    let onEdit: () -> Void
    var body: some View {
        VStack(spacing: 12) {
            Text("All sections are hidden").font(.scaled(20, weight: .bold)).foregroundStyle(MStyle.fg)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text("Show a section to add it back to navigation.")
                .font(.scaled(16)).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
            Button(action: onEdit) {
                Text("Edit navigation tabs").font(.scaled(16, weight: .bold)).foregroundStyle(.white)
                    .padding(.horizontal, 20).padding(.vertical, 12)
                    .background(MStyle.primary, in: Capsule())
            }
            .buttonStyle(.plain).padding(.top, 6)
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MStyle.screen.ignoresSafeArea())
    }
}

// MARK: - ThreadNavigationSidebar (features/threads/ThreadNavigationSidebar.tsx)

/// En-tête de la barre latérale : WorkspaceListHeader accessibilityLabel "<produit>, Threads".
struct MobileScreensSidebarHeaderLabel: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on {
            content.accessibilityElement(children: .combine).accessibilityLabel("Fondation, Threads").accessibilityAddTraits(.isHeader)
        } else {
            content
        }
    }
}

/// Liste vide de la barre latérale des fils (listEmpty) : texte discret aligné à gauche, puis
/// "Add environment" quand aucun environnement n'est prêt.
struct MobileScreensSidebarListEmpty: View {
    enum Kind: Equatable {
        case loading, noEnvironment, searching, searchFailed, noMatch, noThreadsIn(String), noThreads
    }
    let state: Kind
    var onAddEnvironment: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text).font(.scaled(14)).foregroundStyle(MStyle.muted)
                .padding(.horizontal, 8).padding(.vertical, 16)
            if state == .noEnvironment, let onAddEnvironment {
                Button(action: onAddEnvironment) {
                    Label("Add computer", systemImage: "plus").font(.scaled(14, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(MStyle.primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .listRowBackground(Color.clear).listRowSeparator(.hidden)
    }

    var text: String {
        switch state {
        case .loading: return "Loading threads…"
        case .noEnvironment: return "No environments connected"
        case .searching: return "Searching thread messages…"
        case .searchFailed: return "Couldn't search thread messages"
        case .noMatch: return "No matching threads"
        case .noThreadsIn(let p): return "No threads in \(p)"
        case .noThreads: return "No threads yet"
        }
    }
}

enum MobileScreensIPadEvents {
    static let openSettingsName = Notification.Name("fondation.mobile.ipad.openSettings")
    static func openSettings() { NotificationCenter.default.post(name: openSettingsName, object: nil) }
}

/// Volet inspecteur iPad : séparateur "Resize detail pane" + largeur mémorisée (workspace-inspector-pane.tsx).
struct MobileScreensInspectorDivider: View {
    @Binding var width: CGFloat
    var label = "Resize detail pane"
    var body: some View {
        MobileScreensPaneDivider(label: label, width: $width, range: 300...720, direction: -1)
    }
}

// MARK: - RenderErrorBoundary / RenderFailureView

/// RenderErrorBoundary.tsx : une vue qui ne peut pas s'afficher montre "This screen couldn't be displayed"
/// (ou le titre du volet), "Try again. If it keeps happening, copy the details for a bug report.",
/// "Try again" et "Copy details". SwiftUI ne lève pas d'exception de rendu : la panne vient d'un
/// signal explicite (`MobileScreensRenderFailures.report`) ou du réglage de test FONDATION_RENDER_FAIL=<zone>.
@MainActor @Observable
final class MobileScreensRenderFailures {
    static let shared = MobileScreensRenderFailures()
    private(set) var failures: [String: String] = [:]

    init() {
        #if DEBUG // test setting: a value left in the saved defaults must never break a real run
        if let zone = UserDefaults.standard.string(forKey: "FONDATION_RENDER_FAIL"), !zone.isEmpty {
            for z in zone.split(separator: ",") { failures[String(z)] = "RenderError: test failure in \(z)" }
        }
        #endif
    }

    func report(_ zone: String, _ details: String) { failures[zone] = details }
    func clear(_ zone: String) { failures[zone] = nil }
}

struct MobileScreensRenderGuard<Content: View>: View {
    var zone: String?
    let title: String
    var exit: (label: String, run: () -> Void)?
    @ViewBuilder let content: () -> Content
    private let failures = MobileScreensRenderFailures.shared

    var body: some View {
        if let details = failures.failures[zoneKey] {
            MobileScreensRenderFailureView(title: title, details: details, onRetry: { failures.clear(zoneKey) }, exit: exit)
        } else {
            content()
        }
    }

    /// Zone de test : "sidebar", "inspector" ou "screen" selon le titre.
    private var zoneKey: String {
        if let zone { return zone }
        if title.contains("sidebar") { return "sidebar" }
        if title.contains("inspector") { return "inspector" }
        return "screen"
    }
}

struct MobileScreensRenderFailureView: View {
    let title: String
    let details: String
    let onRetry: () -> Void
    var exit: (label: String, run: () -> Void)?
    @State private var copied = false

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle").font(.scaled(30)).foregroundStyle(MStyle.warning)
                .accessibilityHidden(true)
            Text(title).font(.scaled(20, weight: .bold)).foregroundStyle(MStyle.fg).multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text("Try again. If it keeps happening, copy the details for a bug report.")
                .font(.scaled(15)).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button(action: onRetry) {
                    Text("Try again").font(.scaled(15, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 18).padding(.vertical, 11)
                        .background(MStyle.primary, in: Capsule())
                }
                .buttonStyle(.plain)
                Button {
                    UIPasteboard.general.string = details
                    copied = true
                } label: {
                    Text(copied ? "Copied" : "Copy details").font(.scaled(15, weight: .semibold)).foregroundStyle(MStyle.fg)
                        .padding(.horizontal, 18).padding(.vertical, 11)
                        .background(MStyle.chip, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy details")
            }
            if let exit {
                Button(exit.label, action: exit.run).font(.scaled(15, weight: .semibold)).foregroundStyle(MStyle.primary)
            }
        }
        .padding(28)
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MStyle.screen.ignoresSafeArea())
    }
}
