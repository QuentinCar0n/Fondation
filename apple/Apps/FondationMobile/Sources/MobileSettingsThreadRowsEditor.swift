import SwiftUI
import FondationKit

// Settings > Thread rows editor (T3 SettingsThreadRowsRouteScreen.tsx + ThreadRowLayoutLanes.tsx):
// the lines of a row, Row height and how the title and the provider show. The chat rows read the
// same stored values (MobileThreadRowLanes.swift).

/// Editor model: the shared `ThreadRowLayout` plus the names the editor shows.
typealias MSRowLayoutModel = ThreadRowLayout

extension ThreadRowLayout {
    static let labels: [String: String] = [
        "projectIcon": "Project icon", "title": "Thread title", "time": "Time and status", "environment": "Environment",
        "pullRequest": "Pull request", "provider": "Provider", "projectName": "Project name", "branch": "Branch and worktree",
        "subagents": "Running subagents", "issues": "Linked issues",
    ]
    static func label(_ id: String) -> String { isSpacer(id) ? "Spacer" : (labels[id] ?? id) }
}

/// The four lines of the editor (Top, Middle, Bottom, Hidden), the Row height choice and the
/// sheet that sets how the title or the provider shows.
struct MSThreadRowsEditor: View {
    let layout: ThreadRowLayout
    let edit: ((inout ThreadRowLayout) -> Void) -> Void
    @Binding var sameHeight: Bool
    @Binding var providerStyle: String
    @Binding var titleForm: String
    @State private var formFor: String?

    var body: some View {
        MSSection("Layout", footer: "Touch and hold an item to move it.",
                  info: "Touch and hold an item to drag it to another line, or to Hidden to hide it. Tap the title or the provider to change how it shows. A thread's status, such as Working or Done, shows in place of its time. With the time hidden, the status stays at the end of the top line. Environment shows when this device knows several machines.") {
            Button { edit { $0.addSpacer() } } label: {
                Label("Spacer", systemImage: "plus").font(.scaled(16, weight: .medium)).foregroundStyle(T3M.primary)
            }
            .accessibilityLabel("Add spacer")
        } content: {
            ForEach(ThreadRowLayout.lanes, id: \.self) { lane in
                if lane != "top" { MSSeparator() }
                MSLaneView(lane: lane, layout: layout, edit: edit, onChooseForm: { formFor = $0 })
            }
        }
        VStack(alignment: .leading, spacing: 8) {
            MSHeader("Row height")
            HStack(spacing: 10) {
                MSPictureChoice(label: "Fit each thread", sameHeight: false, selected: !sameHeight) { sameHeight = false }
                MSPictureChoice(label: "Same height", sameHeight: true, selected: sameHeight) { sameHeight = true }
            }
        }
        .sheet(item: Binding(get: { formFor.map { MSFormTarget(id: $0) } }, set: { formFor = $0?.id })) { t in
            NavigationStack {
                MSPage {
                    MSSection {
                        if t.id == "title" {
                            MSChoiceGroup(options: [("truncate", "One line", nil), ("wrap", "Wrap to two lines", nil)], selection: titleForm) { titleForm = $0; formFor = nil }
                        } else {
                            MSChoiceGroup(options: [("icon", "Icon only", nil), ("icon-name", "Icon and name", nil)], selection: providerStyle) { providerStyle = $0; formFor = nil }
                        }
                    }
                    if t.id != "title" {
                        MSSection { MSActionRow(icon: "eye.slash", label: "Hide \(ThreadRowLayout.label(t.id))", chevron: false) { edit { $0.move(t.id, to: "hidden") }; formFor = nil } }
                    }
                }
                .navigationTitle("Show \(ThreadRowLayout.label(t.id)) as")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { formFor = nil } } }
            }
            .presentationDetents([.medium])
            .mobileColorScheme()
        }
    }
}

private struct MSFormTarget: Identifiable { let id: String }

/// One line of the editor: movable chips, drop target for a drag.
private struct MSLaneView: View {
    let lane: String
    let layout: ThreadRowLayout
    let edit: ((inout ThreadRowLayout) -> Void) -> Void
    let onChooseForm: (String) -> Void
    @State private var targeted = false

    private static let formIds: [String] = ["title", "provider"]

    private static func laneCap(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }

    var body: some View {
        let items = layout[lane]
        HStack(alignment: .top, spacing: 12) {
            Text(Self.laneCap(lane)).font(MSType.footnote).foregroundStyle(T3M.muted).frame(width: 58, alignment: .leading).padding(.top, 8)
            MSFlow(spacing: 8) {
                if items.isEmpty {
                    Text(lane == "hidden" ? "Drag an item here to hide it." : "Drag an item here.").font(MSType.footnote).foregroundStyle(T3M.muted).padding(.vertical, 8)
                }
                ForEach(items, id: \.self) { id in chip(id) }
            }
        }
        .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(targeted ? T3M.overlay.opacity(0.05) : .clear)
        .dropDestination(for: String.self) { ids, _ in
            for id in ids { edit { $0.move(id, to: lane) } }
            return !ids.isEmpty
        } isTargeted: { targeted = $0 }
    }

    @ViewBuilder private func chipContent(_ id: String) -> some View {
        if ThreadRowLayout.isSpacer(id) {
            Image(systemName: "arrow.left.arrow.right").font(.scaled(12)).foregroundStyle(T3M.muted)
            Text("Spacer").font(MSType.footnote).foregroundStyle(T3M.muted)
        } else {
            Self.sample(id).frame(maxWidth: id == "title" ? 170 : 150, alignment: .leading).fixedSize(horizontal: true, vertical: false)
        }
        if Self.formIds.contains(id) { Image(systemName: "chevron.down").font(.scaled(9, weight: .semibold)).foregroundStyle(T3M.muted) }
    }

    @ViewBuilder private func chipMenu(_ id: String, label: String, others: [String]) -> some View {
        Button("Move \(label) earlier") { edit { $0.shift(id, by: -1) } }
        Button("Move \(label) later") { edit { $0.shift(id, by: 1) } }
        // The title stays on the top line.
        ForEach(id == "title" ? [] : others, id: \.self) { o in
            Button("Move \(label) to \(Self.laneCap(o))") { edit { $0.move(id, to: o) } }
        }
        if ThreadRowLayout.isSpacer(id) {
            Button("Remove \(label)", role: .destructive) { edit { $0.move(id, to: "hidden") } }
        } else if lane != "hidden" && id != "title" {
            Button("Hide \(label)") { edit { $0.move(id, to: "hidden") } }
        }
    }

    private func chip(_ id: String) -> some View {
        let label = ThreadRowLayout.label(id)
        let isSpacer = ThreadRowLayout.isSpacer(id)
        let others = ["top", "middle", "bottom"].filter { $0 != lane }
        let core = HStack(spacing: 5) { chipContent(id) }
            .padding(.horizontal, 12).frame(minWidth: 40, minHeight: 30)
            .background(isSpacer ? Color.clear : T3M.overlay.opacity(0.07), in: Capsule())
            .overlay(Capsule().strokeBorder(isSpacer ? T3M.mutedDecor.opacity(0.5) : .clear, style: StrokeStyle(lineWidth: 1, dash: [3])))
            .onTapGesture { if Self.formIds.contains(id) { onChooseForm(id) } }
            .draggable(id)
            .contextMenu { chipMenu(id, label: label, others: others) }
        return accessible(core, id: id, label: label, others: others)
    }

    /// VoiceOver actions of T3 (ThreadRowLayoutLanes.tsx): earlier, later, the other lines, hide.
    private func accessible(_ v: some View, id: String, label: String, others: [String]) -> some View {
        let canHide = id != "title" && (lane != "hidden" || ThreadRowLayout.isSpacer(id))
        let hideName = ThreadRowLayout.isSpacer(id) ? "Remove \(label)" : "Hide \(label)"
        return v
            .accessibilityLabel(label)
            .accessibilityValue(Self.laneCap(lane))
            .accessibilityHint("Touch and hold for move options")
            .accessibilityActions {
                Button("Move \(label) earlier") { edit { $0.shift(id, by: -1) } }
                Button("Move \(label) later") { edit { $0.shift(id, by: 1) } }
                if id != "title" {
                    ForEach(others, id: \.self) { o in
                        Button("Move \(label) to \(Self.laneCap(o))") { edit { $0.move(id, to: o) } }
                    }
                }
                if canHide { Button(hideName) { edit { $0.move(id, to: "hidden") } } }
            }
    }

    /// Small copy of what the item shows in a row (T3 LayoutChip).
    @ViewBuilder static func sample(_ id: String) -> some View {
        switch id {
        case "projectIcon":
            Text("FD").font(.scaled(9, weight: .bold)).foregroundStyle(T3M.sky)
                .frame(width: 20, height: 20).background(T3M.sky.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
        case "title": Text("Add dynamic workflows to mobile").font(.scaled(16, weight: .medium)).lineLimit(1).truncationMode(.tail)
        case "time": Text("3h").font(MSType.footnote).foregroundStyle(T3M.muted)
        case "environment": Label("Studio Mac", systemImage: "laptopcomputer").font(MSType.footnote).foregroundStyle(T3M.muted).labelStyle(MSTightLabel())
        case "pullRequest": Label("18642", systemImage: "arrow.triangle.pull").font(.scaled(14, design: .monospaced)).foregroundStyle(T3M.emerald).labelStyle(MSTightLabel())
        case "provider": Image(systemName: "sparkle").font(.scaled(14)).foregroundStyle(T3M.muted)
        case "projectName": Text("fondation").font(MSType.footnote).foregroundStyle(T3M.muted)
        case "branch": Label("fondation/mobile-workflows", systemImage: "arrow.triangle.branch").font(MSType.footnote).foregroundStyle(T3M.muted).lineLimit(1).labelStyle(MSTightLabel())
        case "subagents": Label("2", systemImage: "person.2").font(MSType.footnote).foregroundStyle(T3M.muted).labelStyle(MSTightLabel())
        case "issues": Label("#7", systemImage: "smallcircle.filled.circle").font(MSType.footnote).foregroundStyle(T3M.emerald).labelStyle(MSTightLabel())
        default: Text(ThreadRowLayout.label(id)).font(MSType.footnote)
        }
    }
}

struct MSTightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.imageScale(.small); configuration.title }
    }
}

/// Lines that wrap (the editor chips).
struct MSFlow: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, maxX: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > w { x = 0; y += line + spacing; line = 0 }
            x += sz.width + spacing; line = max(line, sz.height); maxX = max(maxX, x - spacing)
        }
        return CGSize(width: min(maxX, w), height: y + line)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX { x = bounds.minX; y += line + spacing; line = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing; line = max(line, sz.height)
        }
    }
}

/// Row height choice: a sketch of three rows and a selection mark.
private struct MSPictureChoice: View {
    let label: String
    let sameHeight: Bool
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(spacing: 4) {
                    ForEach(0..<3, id: \.self) { i in
                        VStack(alignment: .leading, spacing: 3) {
                            Capsule().fill(T3M.overlay.opacity(0.35)).frame(height: 4)
                            if i != 1 || sameHeight { Capsule().fill(T3M.overlay.opacity(i == 1 ? 0 : 0.18)).frame(width: 56, height: 3) }
                        }
                        .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                        .background(T3M.overlay.opacity(0.05), in: RoundedRectangle(cornerRadius: MSMetrics.hig.radius - 12, style: .continuous))
                    }
                }
                HStack(spacing: 8) {
                    ZStack {
                        if selected {
                            Circle().fill(T3M.primary)
                            Image(systemName: "checkmark").font(.scaled(10, weight: .bold)).foregroundStyle(T3M.onPrimary)
                        } else {
                            Circle().stroke(T3M.tertiary, lineWidth: 1.5)
                        }
                    }
                    .frame(width: 20, height: 20)
                    Text(label).font(.scaled(16, weight: selected ? .bold : .medium)).foregroundStyle(selected ? T3M.fg : T3M.muted)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous).stroke(selected ? T3M.primary : .clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}
