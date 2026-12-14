import FondationKit
import SwiftUI
import UIKit

// [ios-screens] Vue partagée iPad de T3 iOS (features/layout) :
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
            Rectangle().fill(dragging ? T3M.primary : T3.hex(0x2A2A2A))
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

    var body: some View {
        VStack {
            if let onAddConnection {
                VStack(spacing: 12) {
                    Text("No environments connected").font(.system(size: 20, weight: .bold)).foregroundStyle(T3M.fg)
                    Text("Add an environment to load projects and start coding sessions.")
                        .font(.system(size: 16)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                    Button(action: onAddConnection) {
                        Label("Add environment", systemImage: "plus").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 20).padding(.vertical, 14)
                            .background(T3M.primary, in: Capsule())
                    }
                    .buttonStyle(.plain).padding(.top, 6)
                }
                .frame(maxWidth: 430)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "sidebar.left").font(.system(size: 34)).foregroundStyle(T3.hex(0x5A5A5A))
                        .accessibilityHidden(true)
                    Text(title).font(.system(size: 20, weight: .bold)).foregroundStyle(T3M.fg).multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    Text(detail).font(.system(size: 16)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                    if let onNewThread, tab == .chats {
                        Button(action: onNewThread) {
                            Text("New thread").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                                .padding(.horizontal, 20).padding(.vertical, 12)
                                .background(T3M.primary, in: Capsule())
                        }
                        .buttonStyle(.plain).padding(.top, 8)
                    }
                }
                .frame(maxWidth: 360)
            }
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3M.screen.ignoresSafeArea())
    }

    private var title: String {
        switch tab {
        case .settings: return "Select a setting"
        case .pullRequests: return "Select a pull request"
        case .issues: return "Select an issue"
        case .chats: return "Select a thread"
        }
    }

    private var detail: String {
        switch tab {
        case .settings: return "Choose a page from the sidebar."
        case .pullRequests: return "Choose a pull request from the sidebar to review it."
        case .issues: return "Choose an issue from the sidebar to read it."
        case .chats: return "Choose a thread from the sidebar or start a new task."
        }
    }
}

/// Barre latérale + détail de l'onglet Chats sur iPad. Sur iPhone, `detail` seul.
struct MobileScreensIPadChatsSplit<Sidebar: View, Detail: View>: View {
    let active: Bool
    /// Un écran est poussé dans le détail : le bouton passe après le bouton Back.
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
                        .overlay(alignment: .trailing) { Rectangle().fill(T3.hex(0x222222)).frame(width: 1 / UIScreen.main.scale) }
                        .transition(.move(edge: .leading))
                    }
                    detail()
                        .frame(maxWidth: .infinity)
                        .overlay(alignment: .topLeading) {
                            Button { withAnimation(.easeOut(duration: 0.25)) { sidebarVisible.toggle() } } label: {
                                Image(systemName: sidebarVisible && wide ? "arrow.up.left.and.arrow.down.right" : "sidebar.left")
                                    .font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.fg)
                                    .frame(width: 44, height: 44)
                                    .mobileScreensGlass(Circle(), interactive: true)
                            }
                            .buttonStyle(.plain)
                            .padding(.leading, detailPushed ? 64 : 12).padding(.top, 2)
                            .accessibilityLabel(sidebarVisible ? (wide ? "Maximize content" : "Hide sidebar") : "Show sidebar")
                        }
                }
            }
        } else {
            detail()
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

/// T3 RenderErrorBoundary.tsx : une vue qui ne peut pas s'afficher montre "This screen couldn't be displayed"
/// (ou le titre du volet), "Try again. If it keeps happening, copy the details for a bug report.",
/// "Try again" et "Copy details". SwiftUI ne lève pas d'exception de rendu : la panne vient d'un
/// signal explicite (`MobileScreensRenderFailures.report`) ou du réglage de test FONDATION_RENDER_FAIL=<zone>.
@MainActor @Observable
final class MobileScreensRenderFailures {
    static let shared = MobileScreensRenderFailures()
    private(set) var failures: [String: String] = [:]

    init() {
        if let zone = UserDefaults.standard.string(forKey: "FONDATION_RENDER_FAIL"), !zone.isEmpty {
            for z in zone.split(separator: ",") { failures[String(z)] = "RenderError: test failure in \(z)" }
        }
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
            Image(systemName: "exclamationmark.triangle").font(.system(size: 30)).foregroundStyle(T3M.warning)
                .accessibilityHidden(true)
            Text(title).font(.system(size: 20, weight: .bold)).foregroundStyle(T3M.fg).multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text("Try again. If it keeps happening, copy the details for a bug report.")
                .font(.system(size: 15)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button(action: onRetry) {
                    Text("Try again").font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 18).padding(.vertical, 11)
                        .background(T3M.primary, in: Capsule())
                }
                .buttonStyle(.plain)
                Button {
                    UIPasteboard.general.string = details
                    copied = true
                } label: {
                    Text(copied ? "Copied" : "Copy details").font(.system(size: 15, weight: .semibold)).foregroundStyle(T3M.fg)
                        .padding(.horizontal, 18).padding(.vertical, 11)
                        .background(T3.hex(0x1F1F1F), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy details")
            }
            if let exit {
                Button(exit.label, action: exit.run).font(.system(size: 15, weight: .semibold)).foregroundStyle(T3M.primary)
            }
        }
        .padding(28)
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3M.screen.ignoresSafeArea())
    }
}
