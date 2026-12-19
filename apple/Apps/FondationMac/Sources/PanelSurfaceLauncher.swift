import SwiftUI
import FondationKit

/// T3 RightPanelTabs `SurfaceLauncher` : panneau ouvert sans onglet. « Open a surface », une ligne par
/// surface (icône, nom, lettre), lettre au clavier pour ouvrir, flèches + Entrée, raison en bulle
/// pour une surface indisponible.
struct PanelSurfaceLauncher: View {
    @Environment(\.colorScheme) private var scheme
    @UIModeSetting private var uiMode
    let availability: PanelSurfaceAvailability
    let onOpen: (RightSurface) -> Void
    @State private var highlight: RightSurface?
    @FocusState private var focused: Bool

    /// Settings > Devices > Use devices: off removes Device from this list.
    @AppStorage(Pref.deviceHub) private var deviceHub = true

    /// Surfaces listed: the four simple ones and Device (while "Use devices" is on), then the
    /// advanced ones in advanced mode (PLAN 2.4). Same rule as the ⌥⌘ shortcuts.
    private var listed: [RightSurface] { RightSurface.offered(advanced: uiMode == .advanced, deviceHub: deviceHub) }
    private var available: [RightSurface] { listed.filter { availability.reason($0) == nil } }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            VStack(spacing: 12) {
                Text("Open a surface").font(.system(size: 13, weight: .medium)).foregroundStyle(T3.fg(scheme))
                VStack(spacing: 2) {
                    ForEach(listed) { s in row(s) }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("fd.panel.launcher")
            }
            .frame(maxWidth: 320)
            .padding(.horizontal, 24)
            Spacer(minLength: 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true; if highlight == nil { highlight = available.first } }
        // Après la fermeture du dernier onglet, la vue retirée (terminal, navigateur) tient encore le
        // premier répondeur au moment de onAppear : on reprend le focus au tour suivant pour que
        // flèches, Entrée et lettres marchent sans clic.
        .task { await Task.yield(); focused = true }
        .onKeyPress(.downArrow) { move(1); return .handled }
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onKeyPress(.return) {
            if let h = highlight { onOpen(h); return .handled }
            return .ignored
        }
        .onKeyPress { press in
            guard press.modifiers.isEmpty, let c = press.characters.lowercased().first,
                  let s = available.first(where: { letter($0).lowercased().first == c }) else { return .ignored }
            onOpen(s)
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Open a surface")
    }

    private func letter(_ s: RightSurface) -> String { s.shortcutKey }

    /// Raccourci global de la surface (boutons ⌘⌥ + lettre de l'en-tête du panneau).
    private func shortcut(_ s: RightSurface) -> String { "⌥⌘" + letter(s) }

    private func move(_ d: Int) {
        let list = available
        guard !list.isEmpty else { return }
        let i = highlight.flatMap { list.firstIndex(of: $0) } ?? (d > 0 ? -1 : list.count)
        highlight = list[(i + d + list.count) % list.count]
    }

    private func row(_ s: RightSurface) -> some View {
        let reason = availability.reason(s)
        let on = reason == nil
        return Button { onOpen(s) } label: {
            HStack(spacing: 10) {
                T3Icon(name: s.t3Icon, size: 16, color: T3.fgMuted(scheme)).frame(width: 16, height: 16)
                Text(s.displayTitle).font(.system(size: 13)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
                Spacer(minLength: 8)
                // Raccourci aligné à droite, chiffres et glyphes à chasse fixe pour une colonne nette.
                Text(shortcut(s)).font(.system(size: 12)).monospacedDigit().tracking(1)
                    .foregroundStyle(T3.fgMuted(scheme).opacity(0.8))
                    .fixedSize()
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 7).fill(highlight == s && on ? T3.fg(scheme).opacity(0.07) : .clear))
            .contentShape(Rectangle())
            .opacity(on ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .disabled(!on)
        .onHover { if $0 && on { highlight = s } }
        .help(reason ?? "\(s.displayTitle) (\(shortcut(s)))")
        .accessibilityIdentifier("fd.panel.launcher.\(s.key)")
        .accessibilityHint(reason ?? "Shortcut \(shortcut(s)). Press \(letter(s)) to open.")
    }
}

// MARK: - Simple mode (docs/ui-simplification/PLAN.md, 2.4)

extension RightSurface {
    /// Hidden in simple mode: Pull request, Linked items, Side chat, Subagents. Device is advanced
    /// too, but `offered` lists it in both modes while Settings > Devices > "Use devices" is on.
    /// An extension's surface shows in both modes (turned off in Settings > Extensions instead).
    var isAdvanced: Bool {
        switch self {
        case .diff, .files, .terminal, .browser: return false
        case .pullRequest, .linkedItems, .device, .sideChat, .subagents: return true
        default: return false
        }
    }

    /// Name shown to the user, the same on the Mac and on iOS: Diff is "Changes", Browser is "Preview".
    /// `rawValue` stays the stored identifier (pop-out windows, saved tabs).
    var displayTitle: String {
        switch self {
        case .diff: return "Changes"
        case .browser: return "Preview"
        default: return title
        }
    }

    /// Order of the Mac panel and of the iOS sheets: Changes, Files, Terminal, Preview, then the
    /// advanced surfaces, then those of enabled extensions (registry order).
    @MainActor static var displayOrder: [RightSurface] { allCases }

    /// Surfaces offered in the given mode, in display order.
    @MainActor static func ordered(advanced: Bool) -> [RightSurface] {
        advanced ? displayOrder : displayOrder.filter { !$0.isAdvanced }
    }

    /// Surfaces of the "+" launcher and of the ⌥⌘ shortcuts (FondationKit `PanelSurfaceOffer`, tested).
    @MainActor static func offered(advanced: Bool, deviceHub: Bool) -> [RightSurface] {
        PanelSurfaceOffer.offered(order: displayOrder, advancedMode: advanced, isAdvanced: { $0.isAdvanced },
                                  device: .device, deviceHub: deviceHub)
    }
}
