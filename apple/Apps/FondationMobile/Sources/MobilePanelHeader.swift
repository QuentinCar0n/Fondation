import FondationKit
import SwiftUI

// iPhone workspace panel (Files, Changes, Terminal, Browser, ...): one header line. The surface chip
// and + on the left (they scroll sideways when they do not fit), the project as a quiet subtitle only
// when there is room, then the surface's own actions (search, refresh) and Close as round 44 pt
// buttons on the right. At accessibility text sizes the surface's actions fold into a ⋯ menu.
// A surface hands its actions to the header through `MobilePanelHeaderActions`, and hides its own
// title row while a host is present (owner review 2026-12-20: the panel had two header rows).

/// One action a surface shows in the panel header.
struct MobilePanelAction: Identifiable {
    let id: String
    let systemImage: String
    let label: String
    var selected = false
    let perform: () -> Void
}

/// The actions of the surface on screen, shown by the panel header.
@MainActor @Observable
final class MobilePanelHeaderActions {
    private(set) var actions: [MobilePanelAction] = []
    private(set) var subtitle: String?
    private var owner: String?

    func set(_ actions: [MobilePanelAction], subtitle: String?, owner: String) {
        self.owner = owner
        self.actions = actions
        self.subtitle = subtitle
    }

    func clear(owner: String) {
        guard self.owner == owner else { return }
        self.owner = nil
        actions = []
        subtitle = nil
    }
}

private struct MobilePanelHeaderActionsKey: EnvironmentKey {
    static let defaultValue: MobilePanelHeaderActions? = nil
}

extension EnvironmentValues {
    /// Set by the iPhone panel: a surface puts its actions in the panel header instead of its own row.
    var mobilePanelHeader: MobilePanelHeaderActions? {
        get { self[MobilePanelHeaderActionsKey.self] }
        set { self[MobilePanelHeaderActionsKey.self] = newValue }
    }
}

/// The one-line header of the iPhone panel.
struct MobilePanelHeaderBar: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @UIModeSetting private var uiMode
    @Binding var surface: MobileSurface
    let host: MobilePanelHeaderActions
    let onClose: () -> Void

    private var folds: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    chip
                    addMenu
                }
                .padding(.leading, 12)
                .padding(.trailing, 4)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .frame(minWidth: 0)
            .layoutPriority(1)
            HStack(spacing: 8) {
                if folds {
                    if !host.actions.isEmpty { moreMenu }
                } else {
                    ForEach(host.actions) { a in
                        Button(action: a.perform) {
                            MobileRoundGlyph(symbol: a.systemImage, size: 16, weight: .semibold)
                                .foregroundStyle(a.selected ? MStyle.primary : MStyle.fg)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(a.label)
                        .accessibilityAddTraits(a.selected ? .isSelected : [])
                        .accessibilityIdentifier("fd.panel.action.\(a.id)")
                    }
                }
                Button(action: onClose) { MobileRoundGlyph(symbol: "xmark", size: 16, weight: .semibold) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close panel")
                    .accessibilityIdentifier("fd.panel.close")
            }
            .fixedSize()
            .padding(.trailing, 12)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .frame(minHeight: 56)
        .animation(MobileMotion.fade, value: host.actions.map(\.id))
    }

    /// The open surface, with the project as a quiet subtitle when the line has room for it.
    private var chip: some View {
        HStack(spacing: 6) {
            FIcon(name: surface.icon, size: 14, color: FStyle.fg(scheme))
            ViewThatFits(in: .horizontal) {
                titleLine(subtitle: host.subtitle)
                titleLine(subtitle: nil)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 36)
        .background(FStyle.pill(scheme), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits([.isHeader, .isSelected])
        .accessibilityIdentifier("fd.panel.chip")
    }

    @ViewBuilder private func titleLine(subtitle: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(surface.displayTitle).textFont(15, weight: .medium).foregroundStyle(FStyle.fg(scheme))
            if let subtitle, !subtitle.isEmpty, !folds {
                Text(subtitle).textFont(14).foregroundStyle(FStyle.fgMuted(scheme))
                    .frame(maxWidth: 160, alignment: .leading)
                    .fixedSize()
            }
        }
        .lineLimit(1)
    }

    private var addMenu: some View {
        Menu {
            Picker("Panel surface", selection: Binding(get: { surface }, set: { s in withAnimation(MobileMotion.fade) { surface = s } })) {
                ForEach(MobileSurface.ordered(advanced: uiMode == .advanced)) { s in
                    Label { Text(s.displayTitle) } icon: { s.menuImage }.tag(s)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "plus")
                .glyphFont(16, weight: .medium)
                .foregroundStyle(FStyle.fgMuted(scheme))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Add panel surface")
        .accessibilityIdentifier("fd.panel.add")
    }

    private var moreMenu: some View {
        Menu {
            ForEach(host.actions) { a in
                Button(action: a.perform) { Label(a.label, systemImage: a.systemImage) }
            }
        } label: {
            MobileRoundGlyph(symbol: "ellipsis", size: 17, weight: .medium)
        }
        .accessibilityLabel("More actions")
        .accessibilityIdentifier("fd.panel.more")
    }
}
