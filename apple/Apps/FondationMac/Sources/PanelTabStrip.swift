import FondationKit
import SwiftUI

// Barre d'onglets du panneau droit de T3 (rightPanelShortcuts) :
// - raisons d'indisponibilité du menu "+" ("Available for Git repositories." ...),
// - menu contextuel d'onglet conditionnel (Open in main view, Rename, Duplicate, Mute tab,
//   Close / Close others / Close to the right / Close all, désactivés comme T3),
// - champ "Device tab name" (double-clic ou Rename sur l'onglet Device),
// - défilement "Scroll tabs left" / "Scroll tabs right" quand les onglets débordent.

/// Disponibilité des surfaces du menu "+" (raisons courtes `Tt` de T3).
struct PanelSurfaceAvailability {
    var hasProject: Bool
    var isGitRepo: Bool
    var hasThread: Bool
    var hasMessages: Bool
    var hasPullRequest: Bool
    var hasLinkedItems: Bool

    @MainActor
    init(store: FondationStoreViewModel) {
        let thread = store.selectedThread
        hasProject = store.activeProject != nil
        // Tant que le statut Git n'est pas chargé, on ne bloque pas le Diff.
        isGitRepo = store.gitStatus?.isRepo ?? true
        hasThread = thread != nil
        hasMessages = (thread?.lastSeq ?? 0) > 0
        let branch = thread?.branch ?? store.gitStatus?.branch
        hasPullRequest = store.pullRequests.contains { $0.headRef == branch } || store.selectedPrDetail != nil
            || ProcessInfo.processInfo.environment["FONDATION_SURFACE"] == "pr"
        hasLinkedItems = !store.pullRequests.isEmpty || !store.issues.isEmpty
            || ProcessInfo.processInfo.environment["FONDATION_SURFACE"] == "linked"
    }

    /// `nil` si la surface est disponible, sinon la raison affichée en bulle (comme T3).
    func reason(_ s: RightSurface) -> String? {
        switch s {
        case .browser: return nil
        case .terminal, .files: return hasProject ? nil : "Available when a project is open."
        case .diff: return hasProject && isGitRepo ? nil : "Available for Git repositories."
        case .pullRequest: return hasPullRequest ? nil : "No pull request on this branch yet."
        case .linkedItems: return hasLinkedItems ? nil : "No linked items available."
        // The Device panel shows this Mac's simulators: it does not depend on a thread.
        case .device: return nil
        case .sideChat: return hasMessages ? nil : "Available after the first message."
        case .subagents: return hasThread ? nil : "Available from a thread."
        default: return nil // an extension's surface does not depend on the project
        }
    }
}

/// Actions du menu contextuel d'un onglet.
struct PanelTabMenuActions {
    var openInMainView: (() -> Void)?
    var rename: (() -> Void)?
    var duplicate: (() -> Void)?
    var toggleMute: (() -> Void)?
    var muted = false
    var close: () -> Void
    var closeOthers: () -> Void
    var closeToRight: () -> Void
    var closeAll: () -> Void
}

/// Menu contextuel d'onglet de T3 (items conditionnels, puis Close / Close others / Close to the right / Close all).
struct PanelTabMenuItems: View {
    let tab: RightSurface
    let index: Int
    let count: Int
    let actions: PanelTabMenuActions

    var body: some View {
        if tab == .sideChat, let open = actions.openInMainView {
            Button("Open in main view", action: open)
        }
        if tab == .device, let rename = actions.rename {
            Button("Rename", action: rename)
        }
        if tab == .browser {
            Button("Duplicate") { actions.duplicate?() }.disabled(actions.duplicate == nil)
            Button(actions.muted ? "Unmute tab" : "Mute tab") { actions.toggleMute?() }.disabled(actions.toggleMute == nil)
        }
        Button("Close", action: actions.close)
        Button("Close others", action: actions.closeOthers).disabled(count <= 1)
        Button("Close to the right", action: actions.closeToRight).disabled(index >= count - 1)
        Button("Close all", action: actions.closeAll).disabled(count == 0)
    }
}

/// Champ "Device tab name" : Entrée valide, Échap annule, perte du focus valide.
struct PanelTabRenameField: View {
    @Environment(\.colorScheme) private var scheme
    let initial: String
    let onCommit: (String?) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(T3.fg(scheme))
            .frame(width: 110, height: 20)
            .padding(.horizontal, 4)
            .background(RoundedRectangle(cornerRadius: 4).fill(T3.fg(scheme).opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(T3.fg(scheme).opacity(0.2), lineWidth: 1))
            .focused($focused)
            .accessibilityLabel("Device tab name")
            .onAppear { text = initial; DispatchQueue.main.async { focused = true } }
            .onSubmit { onCommit(text) }
            .onExitCommand { onCommit(nil) }
            .onChange(of: focused) { _, f in if !f { onCommit(text) } }
    }
}

/// Défilement horizontal des onglets avec les boutons "Scroll tabs left" / "Scroll tabs right" de T3,
/// affichés seulement quand les onglets débordent.
struct PanelTabScroller<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let activeId: String
    @ViewBuilder let content: () -> Content
    @State private var contentWidth: CGFloat = 0
    @State private var viewportWidth: CGFloat = 0
    @State private var offset: CGFloat = 0

    private var overflow: Bool { contentWidth > viewportWidth + 1 }

    var body: some View {
        HStack(spacing: 2) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) { content() }
                        .background(GeometryReader { g in
                            Color.clear
                                .onAppear { contentWidth = g.size.width }
                                .onChange(of: g.size.width) { _, w in contentWidth = w }
                                .preference(key: PanelTabOffsetKey.self, value: -g.frame(in: .named("panel.tabs")).minX)
                        })
                }
                .coordinateSpace(name: "panel.tabs")
                .onPreferenceChange(PanelTabOffsetKey.self) { offset = $0 }
                // Pas plus large que les onglets : le "+" qui suit reste collé au dernier onglet.
                .frame(maxWidth: contentWidth > 0 ? contentWidth : .infinity, alignment: .leading)
                .background(GeometryReader { g in
                    Color.clear
                        .onAppear { viewportWidth = g.size.width }
                        .onChange(of: g.size.width) { _, w in viewportWidth = w }
                })
                .onChange(of: activeId) { _, id in withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) } }
                .overlay(alignment: .trailing) {
                    if overflow {
                        HStack(spacing: 0) {
                            arrow("chevron.left", label: "Scroll tabs left", enabled: offset > 1) { step(-1, proxy) }
                            arrow("chevron.right", label: "Scroll tabs right", enabled: offset < contentWidth - viewportWidth - 1) { step(1, proxy) }
                        }
                        .padding(.leading, 6)
                        .background(T3.canvas(scheme))
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Scroll panel tabs")
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @State private var scrollTarget = 0

    private func step(_ dir: Int, _ proxy: ScrollViewProxy) {
        // Fait défiler d'un onglet : les onglets portent l'id "tab-<index>".
        scrollTarget = max(0, scrollTarget + dir)
        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("tab-\(scrollTarget)", anchor: dir < 0 ? .leading : .trailing) }
    }

    private func arrow(_ symbol: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
                .foregroundStyle(T3.fgMuted(scheme).opacity(enabled ? 1 : 0.4))
                .frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(label)
        .accessibilityLabel(label)
    }
}

private struct PanelTabOffsetKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
