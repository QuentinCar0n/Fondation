import FondationKit
import SwiftUI
import UIKit

// [ios-screens] Vue partagée iPad iOS (features/layout) :
// - AdaptiveWorkspaceLayout.tsx : barre latérale (liste des fils) à côté du détail ; si elle ne peut pas
//   s'afficher, "The sidebar couldn't be displayed" + "Open settings" (RenderFailureView).
// - useSidebarToggle.ts : bouton du détail "Maximize content" (large) / "Hide sidebar" (moyen) / "Show sidebar".
// - WorkspaceEmptyDetail.tsx / WorkspaceListEmptyDetail.tsx : état vide commun (FEmptyState), "Select a chat"
//   + "New chat" ; "Select a pull request" / "Select an issue" / "Select a setting" ; sans ordinateur
//   "No computer connected" + "Add computer".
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
    /// With a store, "Add computer" opens the add sheet here, in place of `onAddConnection`.
    var addStore: FondationStoreViewModel?
    @State private var adding = false

    var body: some View {
        Group {
            if let onAddConnection {
                FEmptyState(String(localized: "No computer connected"), systemImage: "desktopcomputer",
                            message: "Add one to load its projects and chats.", prominent: true,
                            action: ("Add computer", { if addStore == nil { onAddConnection() } else { adding = true } }))
                    .sheet(isPresented: $adding) { if let addStore { MobileAddEnvironmentSheet(store: addStore) } }
            } else {
                FEmptyState(title, systemImage: "sidebar.left", prominent: true,
                            action: tab == .chats ? onNewThread.map { (String(localized: "New chat"), $0) } : nil)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // [w4] Barre de titre « Threads » au-dessus du détail vide des fils.
        .overlay(alignment: .topLeading) {
            if tab == .chats {
                Text("Chats").textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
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
        case .chats: return "Select a chat"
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
                .glyphFont(16, weight: .medium).foregroundStyle(MStyle.fg)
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
            Text("All sections are hidden").textFont(20, weight: .bold).foregroundStyle(MStyle.fg)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text("Show a section to add it back to navigation.")
                .textFont(16).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
            Button(action: onEdit) {
                Text("Edit navigation tabs").textFont(16, weight: .bold).foregroundStyle(.white)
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
            content.accessibilityElement(children: .combine).accessibilityLabel("Fondation, Chats").accessibilityAddTraits(.isHeader)
        } else {
            content
        }
    }
}

/// Empty chat list of the iPad side bar: the shared empty state. With no computer the detail beside it
/// already has the full state and its button (MobileScreensWorkspaceEmptyDetail), so the side bar keeps
/// one quiet line, and takes the full state when it is alone on the screen (compact window).
struct MobileScreensSidebarListEmpty: View {
    enum Kind: Equatable {
        case loading, noEnvironment, searching, searchFailed, noMatch, noThreadsIn(String), noThreads
    }
    let state: Kind
    var onAddEnvironment: (() -> Void)?

    /// A computer is saved and does not answer. The detail then shows the new chat, not "Add computer".
    private var offline: Bool { state == .noEnvironment && !MobileEnvironmentStore.shared.saved.isEmpty }

    var body: some View {
        Group {
            if state == .noEnvironment && !offline {
                // Quiet: beside it, the detail shows the full empty state with the main button.
                VStack(spacing: 0) {
                    Text(text).textFont(15).foregroundStyle(MStyle.muted)
                    if let onAddEnvironment {
                        Button(action: onAddEnvironment) {
                            Text("Add computer").textFont(15, weight: .semibold).foregroundStyle(MStyle.primary)
                                .frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            } else {
                FEmptyState(text, systemImage: symbol, message: message,
                            working: state == .loading || state == .searching,
                            prominent: !offline,
                            action: state == .noEnvironment ? onAddEnvironment.map { ("Add computer", $0) } : nil)
            }
        }
        .listRowBackground(Color.clear).listRowSeparator(.hidden)
    }

    private var message: String? {
        switch state {
        case .noEnvironment: return offline ? "Chats load once it is back." : nil
        case .searchFailed: return "Change the search to try again."
        case .noThreads: return "Start one with New chat."
        case .loading, .searching, .noMatch, .noThreadsIn: return nil
        }
    }

    var text: String {
        switch state {
        case .loading: return "Loading chats"
        case .noEnvironment: return offline ? "Computer offline" : "No computer connected"
        case .searching: return "Searching messages"
        case .searchFailed: return "Couldn't search messages"
        case .noMatch: return "No matching chats"
        case .noThreadsIn(let p): return "No chats in \(p)"
        case .noThreads: return "No chats yet"
        }
    }

    private var symbol: String {
        switch state {
        case .noEnvironment: return "desktopcomputer"
        case .searchFailed: return "exclamationmark.triangle"
        case .searching, .noMatch: return "magnifyingglass"
        case .loading, .noThreadsIn, .noThreads: return "bubble.left.and.bubble.right"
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
            Image(systemName: "exclamationmark.triangle").glyphFont(30).foregroundStyle(MStyle.warning)
                .accessibilityHidden(true)
            Text(title).textFont(20, weight: .bold).foregroundStyle(MStyle.fg).multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text("Try again. If it keeps happening, copy the details for a bug report.")
                .textFont(15).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button(action: onRetry) {
                    Text("Try again").textFont(15, weight: .bold).foregroundStyle(.white)
                        .padding(.horizontal, 18).padding(.vertical, 11)
                        .background(MStyle.primary, in: Capsule())
                }
                .buttonStyle(.plain)
                Button {
                    UIPasteboard.general.string = details
                    copied = true
                } label: {
                    Text(copied ? "Copied" : "Copy details").textFont(15, weight: .semibold).foregroundStyle(MStyle.fg)
                        .padding(.horizontal, 18).padding(.vertical, 11)
                        .background(MStyle.chip, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy details")
            }
            if let exit {
                Button(exit.label, action: exit.run).textFont(15, weight: .semibold).foregroundStyle(MStyle.primary)
            }
        }
        .padding(28)
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MStyle.screen.ignoresSafeArea())
    }
}
