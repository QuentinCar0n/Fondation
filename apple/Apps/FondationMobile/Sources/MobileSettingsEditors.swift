import SwiftUI
import FondationKit

// Sous-pages de réglages iOS à éditeur : Thread rows (SettingsThreadRowsRouteScreen.tsx + ThreadRowLayoutLanes.tsx),
// fiche projet (SettingsProjectOverviewRouteScreen.tsx) et éditeur de tâche planifiée
// (SettingsScheduledTasksRouteScreen.tsx, SettingsScheduledTaskEditorScreen).

// MARK: - Thread rows

/// Disposition des éléments d'une ligne de thread, gardée sur l'appareil (JSON).
struct MSRowLayoutModel: Codable, Equatable {
    var top: [String]
    var middle: [String]
    var bottom: [String]
    var hidden: [String]

    static let standard = MSRowLayoutModel(top: ["projectIcon", "title", "time"], middle: [],
                                           bottom: ["environment", "spacer-1", "pullRequest", "provider"],
                                           hidden: ["projectName", "branch", "subagents", "issues"])

    static let labels: [String: String] = [
        "projectIcon": "Project icon", "title": "Thread title", "time": "Time and status", "environment": "Environment",
        "pullRequest": "Pull request", "provider": "Provider", "projectName": "Project name", "branch": "Branch and worktree",
        "subagents": "Running subagents", "issues": "Linked issues",
    ]
    static func label(_ id: String) -> String { id.hasPrefix("spacer") ? "Spacer" : (labels[id] ?? id) }

    subscript(lane: String) -> [String] {
        get { lane == "top" ? top : lane == "middle" ? middle : lane == "bottom" ? bottom : hidden }
        set {
            switch lane {
            case "top": top = newValue
            case "middle": middle = newValue
            case "bottom": bottom = newValue
            default: hidden = newValue
            }
        }
    }

    func lane(of id: String) -> String? { ["top", "middle", "bottom", "hidden"].first { self[$0].contains(id) } }

    mutating func move(_ id: String, to lane: String, at index: Int? = nil) {
        guard let from = self.lane(of: id) else { return }
        self[from].removeAll { $0 == id }
        // Les espaces ne vont pas dans Hidden : les y déposer les retire.
        if lane == "hidden" && id.hasPrefix("spacer") { return }
        var l = self[lane]
        l.insert(id, at: min(index ?? l.count, l.count))
        self[lane] = l
    }

    mutating func shift(_ id: String, by d: Int) {
        guard let lane = lane(of: id), var l = Optional(self[lane]), let i = l.firstIndex(of: id), l.indices.contains(i + d) else { return }
        l.swapAt(i, i + d)
        self[lane] = l
    }

    mutating func addSpacer() {
        let n = (([top, middle, bottom].flatMap { $0 }.compactMap { Int($0.replacingOccurrences(of: "spacer-", with: "")) }).max() ?? 0) + 1
        bottom.append("spacer-\(n)")
    }
}

struct MobileThreadRowsSettings: View {
    @AppStorage("fondation.mobile.threadRowLayout") private var layoutRaw = ""
    @AppStorage("fondation.mobile.rowSameHeight") private var sameHeight = false
    @AppStorage("fondation.mobile.providerStyle") private var providerStyle = "icon"
    @AppStorage("fondation.mobile.titleForm") private var titleForm = "truncate"
    @AppStorage("fondation.mobile.showBranch") private var showBranch = true
    @AppStorage("fondation.mobile.showMachine") private var showMachine = true
    @AppStorage("fondation.mobile.showProject") private var showProject = true
    @AppStorage("fondation.mobile.showPullRequest") private var showPR = true
    @State private var several = false
    @State private var seed = 0
    @State private var formFor: String?

    private var layout: MSRowLayoutModel {
        (try? JSONDecoder().decode(MSRowLayoutModel.self, from: Data(layoutRaw.utf8))) ?? .standard
    }

    private func edit(_ f: (inout MSRowLayoutModel) -> Void) {
        var l = layout
        f(&l)
        layoutRaw = String(data: (try? JSONEncoder().encode(l)) ?? Data(), encoding: .utf8) ?? ""
        // Les lignes du fil lisent encore ces interrupteurs : Hidden les coupe.
        showProject = !l.hidden.contains("projectName")
        showBranch = !l.hidden.contains("branch")
        showMachine = !l.hidden.contains("environment")
        showPR = !l.hidden.contains("pullRequest")
    }

    var body: some View {
        let l = layout
        MSPage(spacing: 21) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    MSHeader("Preview")
                    Spacer()
                    Button { seed &+= 1 } label: {
                        Label("Randomize", systemImage: "arrow.clockwise").font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.primary)
                    }
                    .accessibilityLabel("Randomize")
                }
                HStack(spacing: 8) {
                    ForEach([false, true], id: \.self) { v in
                        Button { several = v } label: {
                            Text(v ? "Multiple environments" : "One environment")
                                .font(.system(size: 13, weight: several == v ? .bold : .medium))
                                .foregroundStyle(several == v ? T3M.fg : T3M.muted)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity).padding(.vertical, 6)
                                .background(T3M.groupedCard.opacity(several == v ? 1 : 0.6), in: Capsule())
                                .overlay(Capsule().stroke(several == v ? T3M.primary : .clear, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(several == v ? [.isButton, .isSelected] : .isButton)
                    }
                }
                // Aperçu T3 : lignes posées sur le fond, sans carte.
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(MSPreviewThread.samples(seed: seed).enumerated()), id: \.offset) { i, t in
                            if i > 0 { MSSeparator().padding(.leading, 14) }
                            MSPreviewRow(thread: t, layout: l, several: several, sameHeight: sameHeight, providerName: providerStyle == "icon-name", titleLines: titleForm == "truncate" ? 1 : 2)
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
            MSSection("Layout", footer: "Touch and hold an item to move it.",
                      info: "Touch and hold an item to drag it to another line, or to Hidden to hide it. Tap the title, Branch or Environment to change how it shows. A thread's status, such as Working or Done, shows in place of its time. With the time hidden, the status stays at the end of the top line.") {
                trailingSpacer
            } content: {
                ForEach(["top", "middle", "bottom", "hidden"], id: \.self) { lane in
                    MSLaneView(lane: lane, layout: l, edit: edit, onChooseForm: { formFor = $0 })
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                MSHeader("Row height")
                HStack(spacing: 10) {
                    MSPictureChoice(label: "Fit each thread", sameHeight: false, selected: !sameHeight) { sameHeight = false }
                    MSPictureChoice(label: "Same height", sameHeight: true, selected: sameHeight) { sameHeight = true }
                }
            }
            MSTextButton(label: "Reset to default", disabled: l == .standard && !sameHeight, fullWidth: true) {
                edit { $0 = .standard }
                sameHeight = false
            }
            .background(T3M.groupedCard, in: Capsule())
            W4SwipeActionsSection() // [w4] T3 « Swipe actions », lu par la liste des fils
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
                    MSSection { MSActionRow(icon: "eye.slash", label: "Hide \(MSRowLayoutModel.label(t.id))", chevron: false) { edit { $0.move(t.id, to: "hidden") }; formFor = nil } }
                }
                .navigationTitle("Show \(MSRowLayoutModel.label(t.id)) as")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { formFor = nil } } }
            }
            .presentationDetents([.medium])
        }
    }

    private var trailingSpacer: some View {
        Button { edit { $0.addSpacer() } } label: {
            Label("Spacer", systemImage: "plus").font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.primary)
        }
        .accessibilityLabel("Add spacer")
    }
}

private struct MSFormTarget: Identifiable { let id: String }

/// Une ligne de l'éditeur (Top, Middle, Bottom, Hidden) : puces déplaçables, dépôt par glisser.
private struct MSLaneView: View {
    let lane: String
    let layout: MSRowLayoutModel
    let edit: ((inout MSRowLayoutModel) -> Void) -> Void
    let onChooseForm: (String) -> Void
    @State private var targeted = false

    var body: some View {
        let items = layout[lane]
        let name = lane.prefix(1).uppercased() + lane.dropFirst()
        HStack(alignment: .top, spacing: 12) {
            Text(name).font(MSType.footnote).foregroundStyle(T3M.muted).frame(width: 58, alignment: .leading).padding(.top, 8)
            MSFlow(spacing: 8) {
                if items.isEmpty {
                    Text(lane == "hidden" ? "Drag an item here to hide it." : "Drag an item here.").font(MSType.footnote).foregroundStyle(T3M.muted).padding(.vertical, 8)
                }
                ForEach(items, id: \.self) { id in chip(id) }
            }
        }
        .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(targeted ? Color.white.opacity(0.05) : .clear)
        .dropDestination(for: String.self) { ids, _ in
            for id in ids { edit { $0.move(id, to: lane) } }
            return !ids.isEmpty
        } isTargeted: { targeted = $0 }
    }

    private static let formIds: [String] = ["title", "branch", "environment", "provider"]

    private static func laneCap(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }

    @ViewBuilder private func chipContent(_ id: String) -> some View {
        if id.hasPrefix("spacer") {
            Image(systemName: "arrow.left.arrow.right").font(.system(size: 12)).foregroundStyle(T3M.muted)
            Text("Spacer").font(MSType.footnote).foregroundStyle(T3M.muted)
        } else {
            let width: CGFloat = id == "title" ? 170 : 150
            Self.sample(id).frame(maxWidth: width, alignment: .leading).fixedSize(horizontal: true, vertical: false)
        }
        if Self.formIds.contains(id) { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(T3M.muted) }
    }

    @ViewBuilder private func chipMenu(_ id: String, label: String, others: [String]) -> some View {
        Button("Move \(label) earlier") { edit { $0.shift(id, by: -1) } }
        Button("Move \(label) later") { edit { $0.shift(id, by: 1) } }
        ForEach(others, id: \.self) { o in
            Button("Move \(label) to \(Self.laneCap(o))") { edit { $0.move(id, to: o) } }
        }
        if id.hasPrefix("spacer") {
            Button("Remove \(label)", role: .destructive) { edit { $0.move(id, to: "hidden") } }
        } else if lane != "hidden" {
            Button("Hide \(label)") { edit { $0.move(id, to: "hidden") } }
        }
    }

    private func chipCore(_ id: String, label: String, others: [String]) -> some View {
        let isSpacer: Bool = id.hasPrefix("spacer")
        let fill: Color = isSpacer ? Color.clear : Color.white.opacity(0.07)
        let stroke: Color = isSpacer ? T3M.muted.opacity(0.5) : Color.clear
        return HStack(spacing: 5) { chipContent(id) }
            .padding(.horizontal, 12).frame(minWidth: 40, minHeight: 30)
            .background(fill, in: Capsule())
            .overlay(Capsule().strokeBorder(stroke, style: StrokeStyle(lineWidth: 1, dash: [3])))
            .onTapGesture { if Self.formIds.contains(id) { onChooseForm(id) } }
            .draggable(id)
            .contextMenu { chipMenu(id, label: label, others: others) }
    }

    private func chip(_ id: String) -> some View {
        let label = MSRowLayoutModel.label(id)
        let others = ["top", "middle", "bottom"].filter { $0 != lane }
        let laneName: String = Self.laneCap(lane), first: String = others[0], second: String = others[1]
        let moveFirst: String = "Move \(label) to \(Self.laneCap(first))", moveSecond: String = "Move \(label) to \(Self.laneCap(second))"
        let earlier: String = "Move \(label) earlier", later: String = "Move \(label) later"
        let hideName: String = id.hasPrefix("spacer") ? "Remove \(label)" : "Hide \(label)"
        let canHide: Bool = lane != "hidden" || id.hasPrefix("spacer")
        let labelled = chipCore(id, label: label, others: others)
        .accessibilityLabel(label)
        .accessibilityValue(laneName)
        .accessibilityHint("Touch and hold for move options")
        // Actions VoiceOver de T3 (ThreadRowLayoutLanes.tsx) : earlier, later, autres lignes, masquer.
        let moves = labelled
        .accessibilityAction(named: Text(earlier)) { edit { $0.shift(id, by: -1) } }
        .accessibilityAction(named: Text(later)) { edit { $0.shift(id, by: 1) } }
        return moves
        .accessibilityAction(named: Text(moveFirst)) { edit { $0.move(id, to: first) } }
        .accessibilityAction(named: Text(moveSecond)) { edit { $0.move(id, to: second) } }
        .accessibilityAction(named: Text(hideName)) { if canHide { edit { $0.move(id, to: "hidden") } } }
    }

    /// Petite copie de ce que l'élément affiche dans la ligne d'exemple (LayoutChip de T3).
    @ViewBuilder static func sample(_ id: String) -> some View {
        switch id {
        case "projectIcon":
            Text("FD").font(.system(size: 9, weight: .bold)).foregroundStyle(Color(red: 0.45, green: 0.62, blue: 1))
                .frame(width: 20, height: 20).background(Color(red: 0.45, green: 0.62, blue: 1).opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
        case "title": Text("Add dynamic workflows to mobile").font(.system(size: 16, weight: .medium)).lineLimit(1).truncationMode(.tail)
        case "time": Text("3h").font(MSType.footnote).foregroundStyle(T3M.muted)
        case "environment": Label("Studio Mac", systemImage: "laptopcomputer").font(MSType.footnote).foregroundStyle(T3M.muted).labelStyle(MSTightLabel())
        case "pullRequest": Label("18642", systemImage: "arrow.triangle.pull").font(.system(size: 14, design: .monospaced)).foregroundStyle(Color(red: 0.66, green: 0.55, blue: 1)).labelStyle(MSTightLabel())
        case "provider": Image(systemName: "sparkle").font(.system(size: 14)).foregroundStyle(T3M.muted)
        case "projectName": Text("fondation").font(MSType.footnote).foregroundStyle(T3M.muted)
        case "branch": Label("fondation/mobile-workflows", systemImage: "folder").font(MSType.footnote).foregroundStyle(T3M.muted).lineLimit(1).labelStyle(MSTightLabel())
        case "subagents": Label("2", systemImage: "person.2").font(MSType.footnote).foregroundStyle(T3M.muted).labelStyle(MSTightLabel())
        case "issues": Label("+2", systemImage: "circle.dotted").font(MSType.footnote).foregroundStyle(T3M.muted).labelStyle(MSTightLabel())
        default: Text(MSRowLayoutModel.label(id)).font(MSType.footnote)
        }
    }
}

struct MSTightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.imageScale(.small); configuration.title }
    }
}

/// Disposition en lignes qui passent à la ligne (puces de l'éditeur).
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

/// Fils d'exemple de l'aperçu (mêmes titres et états que l'aperçu de T3).
struct MSPreviewThread {
    let project: String
    let title: String
    let status: String
    let tint: Color
    let pr: String?
    let branch: String
    let remote: Bool

    static let all: [MSPreviewThread] = [
        .init(project: "FD", title: "Add dynamic workflows to mobile", status: "Working 4m", tint: T3M.sky, pr: "18642", branch: "fondation/mobile-workflows", remote: false),
        .init(project: "WS", title: "Rename the settings sections", status: "Input", tint: T3M.indigo, pr: nil, branch: "settings-copy", remote: true),
        .init(project: "FD", title: "Fix the flaky deploy check", status: "Done", tint: T3M.emerald, pr: "18630", branch: "fix/deploy-check", remote: false),
        .init(project: "WS", title: "Upgrade the editor to the new API", status: "Approval", tint: T3M.warning, pr: "18660", branch: "editor-api", remote: true),
        .init(project: "WS", title: "Review the onboarding copy", status: "Woke", tint: T3M.warning, pr: nil, branch: "onboarding", remote: false),
    ]

    static func samples(seed: Int) -> [MSPreviewThread] {
        guard seed != 0 else { return all }
        var rng = SplitMix(seed: UInt64(seed))
        return all.shuffled(using: &rng)
    }

    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }
}

/// Ligne d'aperçu dessinée selon la disposition choisie.
private struct MSPreviewRow: View {
    let thread: MSPreviewThread
    let layout: MSRowLayoutModel
    let several: Bool
    let sameHeight: Bool
    let providerName: Bool
    var titleLines = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            line(layout.top, primary: true)
            if !layout.middle.isEmpty || sameHeight { line(layout.middle, primary: false) }
            if !layout.bottom.isEmpty || sameHeight { line(layout.bottom, primary: false) }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(thread.title), \(thread.status.components(separatedBy: " ").first ?? thread.status)")
    }

    @ViewBuilder private func line(_ items: [String], primary: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            ForEach(items, id: \.self) { id in item(id) }
            if !items.contains(where: { $0.hasPrefix("spacer") }) { Spacer(minLength: 0) }
            if !layout.top.contains("time") && primary { status }
        }
        .frame(minHeight: primary ? 22 : 16)
    }

    @ViewBuilder private func item(_ id: String) -> some View {
        switch id {
        case "projectIcon":
            Text(thread.project).font(.system(size: 9, weight: .bold)).foregroundStyle(T3M.sky)
                .frame(width: 20, height: 18).background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
        case "title": Text(thread.title).font(.system(size: 16)).lineLimit(titleLines)
        case "time": Spacer(minLength: 4); status
        case "environment":
            if several { Label(thread.remote ? "Studio Mac" : "This Mac", systemImage: "laptopcomputer").font(.system(size: 13)).foregroundStyle(T3M.muted) }
        case "pullRequest":
            if let pr = thread.pr {
                HStack(spacing: 3) {
                    Image(systemName: thread.status == "Done" ? "arrow.triangle.merge" : "arrow.triangle.pull").font(.system(size: 11))
                    Text(pr).font(.system(size: 13, design: .monospaced))
                }
                .foregroundStyle(thread.status == "Done" ? T3M.indigo : thread.status.hasPrefix("Working") ? T3M.emerald : T3M.muted)
            }
        case "provider":
            HStack(spacing: 3) {
                Image(systemName: "sparkle").font(.system(size: 11))
                if providerName { Text("Claude").font(.system(size: 13)) }
            }
            .foregroundStyle(T3M.muted)
        case "projectName": Text("fondation").font(.system(size: 13)).foregroundStyle(T3M.muted)
        case "branch": Label(thread.branch, systemImage: "arrow.triangle.branch").font(.system(size: 13)).foregroundStyle(T3M.muted).lineLimit(1)
        case "subagents": Label("2", systemImage: "person.2").font(.system(size: 13)).foregroundStyle(T3M.muted)
        case "issues": Label("+2", systemImage: "smallcircle.filled.circle").font(.system(size: 13)).foregroundStyle(T3M.muted)
        default: Spacer(minLength: 4)
        }
    }

    /// Icônes de statut de l'aperçu T3 (Working, Input, Done, Approval, Woke).
    static func statusIcon(_ status: String) -> String {
        if status.hasPrefix("Working") { return "circle.dotted" }
        switch status {
        case "Input": return "text.bubble"
        case "Done": return "checkmark.circle"
        case "Approval": return "exclamationmark.shield"
        case "Woke": return "alarm"
        default: return "circle"
        }
    }

    private var status: some View {
        HStack(spacing: 4) {
            Image(systemName: Self.statusIcon(thread.status)).font(.system(size: 12, weight: .semibold))
            Text(thread.status).font(.system(size: 13, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(thread.tint).fixedSize()
    }
}

/// PictureChoice : carte croquis + rond de sélection (Row height).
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
                            if i != 1 || sameHeight { Capsule().fill(Color.white.opacity(i == 1 ? 0.0 : 0.18)).frame(width: 40, height: 3) }
                            Capsule().fill(Color.white.opacity(0.35)).frame(height: 4)
                            if i == 0 || sameHeight { Capsule().fill(Color.white.opacity(i == 0 ? 0.18 : 0)).frame(width: 56, height: 3) }
                        }
                        .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: MSMetrics.hig.radius - 12, style: .continuous))
                    }
                }
                HStack(spacing: 8) {
                    ZStack {
                        if selected {
                            Circle().fill(T3M.primary)
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        } else {
                            Circle().stroke(T3M.tertiary, lineWidth: 1.5)
                        }
                    }
                    .frame(width: 20, height: 20)
                    Text(label).font(.system(size: 16, weight: selected ? .bold : .medium)).foregroundStyle(selected ? T3M.fg : T3M.muted)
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

// MARK: - Fiche projet (SettingsProjectOverviewRouteScreen.tsx, ProjectRepositoriesSection.tsx)

/// Dépôt trouvé par GET /api/projects/{id}/repositories.
struct MSProjectRepo: Decodable, Hashable {
    let name: String
    let relativePath: String
    let repositoryPath: String
    enum CodingKeys: String, CodingKey { case name, relativePath = "relative_path", repositoryPath = "repository_path" }
}

struct MobileProjectOverview: View {
    @Bindable var store: FondationStoreViewModel
    let project: Project
    @State private var draft: String?
    @State private var prefs = MSServerPrefs()
    @State private var confirmRemove = false
    @State private var confirmRemoveCheckout = false
    @State private var repos: [MSProjectRepo] = []
    @State private var tracked: [String] = []
    @State private var reposLoaded = false
    @State private var removingFolder: MSProjectRepo?
    @State private var error: (String, String)?
    static let maxFolders = 128

    private var trackedKey: String { "project.\(project.id).folders" }

    var body: some View {
        let host: String = msHostLabel(store)
        let checkouts = 1
        // Chaîne découpée en étapes : chaque fonction est vérifiée séparément (temps de type-check Xcode 26).
        return alerts(page(host: host, checkouts: checkouts), host: host, checkouts: checkouts)
    }

    private func page(host: String, checkouts: Int) -> some View {
        MSPage(spacing: 21) {
            projectHeader(checkouts)
            nameSection
            organizeSection
            checkoutsSection(host)
            repositoriesSection(host)
            MSSection("Remove this project everywhere", footer: "Files on disk are not touched.") {
                MSActionRow(icon: "trash", label: "Remove project", hint: "Deletes the project entry and its threads. Files on disk are not touched.", danger: true, chevron: false) {
                    // T3 vérifie l'accès avant toute confirmation. Réglage de test `project-fail` : accès refusé.
                    if MSTest.on("project-fail") { error = ("Failed to remove project", msRemovalDeniedMessage(store)) } else { confirmRemove = true }
                }
            }
        }
    }

    private func projectHeader(_ checkouts: Int) -> some View {
        let checkoutsText: String = checkouts == 1 ? "1 checkout" : "\(checkouts) checkouts"
        return HStack(spacing: 12) {
            Text(project.monogram).font(.system(size: 15, weight: .bold)).foregroundStyle(T3M.sky)
                .frame(width: 44, height: 44).background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name).font(.system(size: 21, weight: .semibold))
                Text(checkoutsText).font(MSType.footnote).foregroundStyle(T3M.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var nameBinding: Binding<String> {
        let name: String = draft ?? project.name
        return Binding(get: { name }, set: { draft = $0 })
    }

    private var nameSection: some View {
        MSSection("Project name") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    TextField("Project name", text: nameBinding)
                        .submitLabel(.done).onSubmit(save)
                        .padding(.horizontal, 12).frame(minHeight: 44)
                        .msInnerField()
                        .accessibilityLabel("Project name")
                    if let d = draft, !d.trimmingCharacters(in: .whitespaces).isEmpty, d != project.name {
                        Button("Save", action: save).buttonStyle(.bordered).accessibilityLabel("Save project name")
                    }
                }
            }
            .padding(MSMetrics.innerPad)
        }
    }

    private var pinnedBinding: Binding<Bool> {
        Binding(get: { prefs.values["project.\(project.id).pinned"] ?? false }, set: { organize("pinned", $0) })
    }

    private var organizeSection: some View {
        let archived: Bool = prefs.values["project.\(project.id).archived"] ?? false
        let archiveLabel: String = archived ? "Unarchive project" : "Archive project"
        let archiveText: String = archived ? "Hidden from project pickers. Threads and files are kept." : "Hides the project from project pickers. Threads and files are kept."
        let organizeFooter: String? = store.isConnected ? nil : "Connect every machine with this project to change Pin."
        return MSSection("Organize", footer: organizeFooter) {
            // T3 : l'épingle vit sur chaque machine du projet ; hors connexion, elle ne peut pas changer.
            MSSwitch(icon: "pin", label: "Pin", hint: "Pinned projects come first in project pickers.",
                     isOn: pinnedBinding, disabled: !store.isConnected)
            MSActionRow(icon: "archivebox", label: archiveLabel, hint: archiveText, value: archived ? "Archived" : nil,
                        separated: true, chevron: false) { organize("archived", !archived) }
        }
    }

    private func checkoutsSection(_ host: String) -> some View {
        MSSection("Checkouts") {
            VStack(alignment: .leading, spacing: 2) {
                Text(host).font(MSType.body)
                Text(project.rootPath).font(MSType.footnote).foregroundStyle(T3M.muted).textSelection(.enabled)
            }
            .padding(.horizontal, 16).padding(.vertical, 11).frame(maxWidth: .infinity, alignment: .leading)
            MSActionRow(icon: "minus.circle", label: "Remove checkout", hint: "Deletes the selected machine's checkout entries and their threads. Other machines and files on disk are not touched.",
                        separated: true, danger: true, chevron: false) { confirmRemoveCheckout = true }
                .accessibilityLabel("Remove checkout \(project.rootPath)")
        }
    }

    private var removingFolderShown: Binding<Bool> {
        Binding(get: { removingFolder != nil }, set: { if !$0 { removingFolder = nil } })
    }
    private var errorShown: Binding<Bool> {
        Binding(get: { error != nil }, set: { if !$0 { error = nil } })
    }

    private func alerts<V: View>(_ content: V, host: String, checkouts: Int) -> some View {
        let environments: String = checkouts == 1 ? "1 environment" : "\(checkouts) environments"
        let errorTitle: String = error?.0 ?? ""
        let errorMessage: String = error?.1 ?? ""
        return content
            .alert("Remove project", isPresented: $confirmRemove) {
                Button("Cancel", role: .cancel) {}
                Button("Remove project", role: .destructive) { remove() }
            } message: { Text("Remove “\(project.name)” and its threads from \(environments)? Files on disk are not touched.") }
            .alert("Remove checkout", isPresented: $confirmRemoveCheckout) {
                Button("Cancel", role: .cancel) {}
                Button("Remove checkout", role: .destructive) { remove() }
            } message: { Text("Remove the checkout \(project.rootPath) on \(host) and its threads? Files on disk are not touched.") }
            .alert("Remove folder", isPresented: removingFolderShown, presenting: removingFolder) { f in
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) { Task { await setTracked(tracked.filter { $0 != f.repositoryPath }) } }
            } message: { f in Text("Agents in this project stop working in \(f.name). Files on disk are not touched.") }
            .alert(errorTitle, isPresented: errorShown) { Button("OK", role: .cancel) {} } message: { Text(errorMessage) }
            .task(id: project.id) {
                prefs.loaded = false
                await prefs.load(store, bools: ["project.\(project.id).pinned": false, "project.\(project.id).archived": false])
                await loadRepos()
            }
    }

    @ViewBuilder private func repositoriesSection(_ host: String) -> some View {
        let nested = repos.filter { $0.relativePath != "." }
        MSSection("Repositories · \(host)") {
            ForEach(Array(repos.enumerated()), id: \.element) { i, r in
                let isRoot = r.relativePath == "."
                let isTracked = isRoot || tracked.contains(r.repositoryPath)
                VStack(spacing: 0) {
                    if i > 0 { MSSeparator(icon: true) }
                    MSRowLayout(icon: "folder", label: r.name, detail: isRoot ? project.defaultBranch : r.relativePath) {
                        if !isRoot {
                            if isTracked {
                                Button { removingFolder = r } label: { Image(systemName: "minus.circle").foregroundStyle(T3M.danger) }
                                    .buttonStyle(.plain).accessibilityLabel("Remove \(r.name) from the project")
                            } else {
                                Button { add(r) } label: { Image(systemName: "plus.circle").foregroundStyle(T3M.primary) }
                                    .buttonStyle(.plain).accessibilityLabel("Add \(r.name)")
                            }
                        }
                    }
                }
            }
            if repos.isEmpty {
                MSRowLayout(icon: "folder", label: (project.rootPath as NSString).lastPathComponent, detail: project.defaultBranch)
            }
            // T3 FOLDER_STATE_LABELS missing : dossier suivi que le démon ne trouve plus sur le disque.
            ForEach(tracked.filter { p in reposLoaded && !repos.contains { $0.repositoryPath == p } }, id: \.self) { path in
                MSSeparator(icon: true)
                MSRowLayout(icon: "folder.badge.questionmark", label: (path as NSString).lastPathComponent, detail: "Missing") {
                    Button { Task { await setTracked(tracked.filter { $0 != path }) } } label: { Image(systemName: "minus.circle").foregroundStyle(T3M.danger) }
                        .buttonStyle(.plain).accessibilityLabel("Remove \((path as NSString).lastPathComponent) from the project")
                }
            }
            if nested.isEmpty { EmptyView() }
        }
    }

    private func add(_ r: MSProjectRepo) {
        // Réglage de test `repos-max3` : plafond abaissé à 3 dossiers pour capturer l'alerte.
        let maxFolders = MSTest.on("repos-max3") ? 3 : Self.maxFolders
        guard tracked.count < maxFolders else {
            error = ("Too many folders", "A project can cover up to \(maxFolders) folders.")
            return
        }
        Task { await setTracked(tracked + [r.repositoryPath]) }
    }

    private func setTracked(_ list: [String]) async {
        if !MSTest.on("repos-fail"), await store.putKV(trackedKey, json: (try? JSONEncoder().encode(list)) ?? Data()) {
            tracked = list
        } else {
            error = ("Failed to update repositories", "An error occurred.")
        }
    }

    private func loadRepos() async {
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/projects/\(project.id)/repositories"))
        req.timeoutInterval = 15
        if let (d, _) = try? await URLSession.shared.data(for: req), let list = try? JSONDecoder().decode([MSProjectRepo].self, from: d) { repos = list; reposLoaded = true }
        if let d = await store.fetchKV(trackedKey), let list = try? JSONDecoder().decode([String].self, from: d) { tracked = list }
    }

    /// T3 organize : un refus d'accès (403) donne « Failed to update project / This connection can no longer
    /// change it. », tout autre échec « Failed to update "<projet>" / An error occurred. ». L'état revient en arrière.
    private func organize(_ field: String, _ value: Bool) {
        let key = "project.\(project.id).\(field)"
        let before = prefs.values[key] ?? false
        prefs.values[key] = value
        Task {
            let code = await store.putKVStatus("settings.\(key)", json: (try? JSONEncoder().encode(value)) ?? Data())
            guard !(200..<300).contains(code) else { return }
            prefs.values[key] = before
            error = code == 403 ? ("Failed to update project", "This connection can no longer change it.")
                : ("Failed to update \"\(project.name)\"", "An error occurred.")
        }
    }

    /// T3 removeMembers : 403 = « Failed to remove project / This connection cannot change projects in <env>. »,
    /// autre échec (projet toujours là) = « Failed to remove "<projet>" / An error occurred. ».
    private func remove() {
        let denied = msRemovalDeniedMessage(store)
        Task {
            let code = await store.deleteProject(project.id)
            if code == 403 { error = ("Failed to remove project", denied) ; return }
            if !(200..<300).contains(code) || store.shell?.projects.contains(where: { $0.id == project.id }) == true {
                error = ("Failed to remove \"\(project.name)\"", "An error occurred.")
                return
            }
            MSFilter.shared.projectId = nil
        }
    }

    private func save() {
        guard let d = draft?.trimmingCharacters(in: .whitespaces), !d.isEmpty, d != project.name else { return }
        Task {
            // Réglage de test `project-fail` : le renommage n'est pas envoyé et échoue.
            if !MSTest.on("project-fail") { await store.updateProject(project.id, name: d) }
            if store.shell?.projects.first(where: { $0.id == project.id })?.name == d { draft = nil }
            else { error = ("Failed to update \"\(project.name)\"", "An error occurred.") }
        }
    }
}

// MARK: - Éditeur de tâche planifiée

struct MobileScheduledTaskEditor: View {
    @Bindable var store: FondationStoreViewModel
    let task: ScheduledTask?
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var prompt = ""
    @State private var projectId = ""
    @State private var providerId = ""
    @State private var runIn = "worktree"
    @State private var interval: UInt64 = 86_400
    @State private var loaded = false
    @State private var saving = false
    @State private var confirmDiscard = false
    @State private var incomplete = false

    private static let intervals: [(UInt64, String)] = [(3_600, "Every hour"), (86_400, "Every day"), (604_800, "Every week")]

    private var hasChanges: Bool {
        guard let t = task else { return !title.isEmpty || !prompt.isEmpty }
        return t.title != title || t.prompt != prompt || t.projectId != projectId || t.providerInstanceId != providerId || t.intervalSecs != interval
    }

    var body: some View {
        let projects = store.shell?.projects ?? []
        MSPage(spacing: 21) {
            MSSection {
                MSRowLayout(icon: "laptopcomputer", label: "Runs on", detail: msHostLabel(store))
            }
            MSSection("Task") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Name").font(MSType.footnoteMedium).foregroundStyle(T3M.muted)
                    TextField("Check for issues", text: $title).accessibilityLabel("Name")
                        .padding(.horizontal, 12).frame(minHeight: 44)
                        .msInnerField()
                    Text("Prompt").font(MSType.footnoteMedium).foregroundStyle(T3M.muted).padding(.top, 4)
                    TextField("What should the agent do on each run?", text: $prompt, axis: .vertical).lineLimit(4...10)
                        .accessibilityLabel("Prompt")
                        .padding(12)
                        .msInnerField()
                }
                .padding(MSMetrics.innerPad)
            }
            MSSection("Context") {
                Menu {
                    ForEach(store.userProjects) { p in MSMenuCheck(title: p.name, on: projectId == p.id) { projectId = p.id } }
                } label: {
                    MSRowLayout(icon: "folder", label: "Project", detail: projects.first { $0.id == projectId }?.name ?? (projects.isEmpty ? "No projects available" : "Choose project"))
                        .contentShape(Rectangle())
                }
                .buttonStyle(MSPressStyle())
                MSSeparator()
                Menu {
                    ForEach(store.providers) { p in MSMenuCheck(title: p.label, on: providerId == p.instanceId) { providerId = p.instanceId } }
                } label: {
                    MSRowLayout(icon: "cpu", label: "Model", detail: store.providers.first { $0.instanceId == providerId }?.label ?? (store.providers.isEmpty ? "No models available" : "Choose model"))
                        .contentShape(Rectangle())
                }
                .buttonStyle(MSPressStyle())
            }
            MSSection("Workspace") {
                Menu {
                    MSMenuCheck(title: "New worktree", on: runIn == "worktree") { runIn = "worktree" }
                    MSMenuCheck(title: "Project checkout", on: runIn == "checkout") { runIn = "checkout" }
                } label: {
                    MSRowLayout(icon: "square.on.square", label: "Run in", detail: runIn == "worktree" ? "New worktree" : "Project checkout").contentShape(Rectangle())
                }
                .buttonStyle(MSPressStyle())
            }
            MSSection("Schedule") {
                MSChoiceGroup(options: Self.intervals.map { ($0.0, $0.1, nil) }, selection: interval) { interval = $0 }
            }
        }
        .navigationTitle(task == nil ? "New scheduled task" : "Edit scheduled task")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(hasChanges)
        .toolbar {
            if hasChanges {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { confirmDiscard = true } }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Save", action: save).disabled(saving || !hasChanges)
            }
        }
        .confirmationDialog("Discard changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        } message: { Text("Your unsaved changes will be lost.") }
        .alert("Incomplete task", isPresented: $incomplete) { Button("OK", role: .cancel) {} } message: {
            Text("Add a name, prompt, project, model, valid schedule, and checkout path if needed.")
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            if let t = task {
                title = t.title; prompt = t.prompt; projectId = t.projectId; providerId = t.providerInstanceId; interval = t.intervalSecs
            } else {
                projectId = MSFilter.shared.projectId.flatMap { isBotProject($0) ? nil : $0 } ?? store.userProjects.first?.id ?? ""
                providerId = store.settings?.defaultProviderInstanceId ?? store.providers.first?.instanceId ?? ""
            }
        }
    }

    private func save() {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines), text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !text.isEmpty, !projectId.isEmpty, !providerId.isEmpty else { incomplete = true; return }
        saving = true
        Task {
            if var t = task {
                t.title = name; t.prompt = text; t.projectId = projectId; t.providerInstanceId = providerId; t.intervalSecs = interval
                await store.upsertSchedule(t)
            } else {
                await store.addScheduledTask(projectId: projectId, title: name, prompt: text, intervalSecs: interval)
            }
            saving = false
            dismiss()
        }
    }
}

/// T3 checkRemovalAccess : le nom de l'environnement quand il est connu, sinon « this environment ».
/// Fondation : le nom vient de `environment.hostname` ; vide ou absent veut dire inconnu.
@MainActor
func msRemovalDeniedMessage(_ store: FondationStoreViewModel) -> String {
    let name = store.shell?.environment.hostname.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return name.isEmpty
        ? "This connection cannot change projects in this environment."
        : "This connection cannot change projects in \(name)."
}
