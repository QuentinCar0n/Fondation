import SwiftUI
import UIKit
import FondationKit

// [threads-A] Liste des fils, éléments de thread-list-v2-items.tsx et ThreadArrangementSheet.tsx (T3 mobile) :
// - feuille « Arrange threads » (glisser pour réordonner, épingler ou régler, Move up / Move down),
// - dossiers de projet du mode « Boring sidebar (group by project) » avec « New thread in <projet> »,
// - pastille d'issue liée (« Open issue #7 »), menus Organize et « Auto-settle behavior ».

// MARK: - Ordre manuel (T3 pinOrderKey / activeOrderKey)

enum MobileThreadArrange {
    enum Section: String { case pinned, active, snoozed, settled }

    /// Rang manuel d'abord absent (nouveaux fils en tête, ordre du démon), puis rang croissant.
    static func ordered(_ threads: [ThreadSummary], rank: (ThreadSummary) -> Int64?) -> [ThreadSummary] {
        let unranked = threads.filter { rank($0) == nil }
        let ranked = threads.filter { rank($0) != nil }.sorted { (rank($0) ?? 0) < (rank($1) ?? 0) }
        return unranked + ranked
    }

    static func pinnedOrdered(_ threads: [ThreadSummary]) -> [ThreadSummary] { ThreadListOrder.pinned(threads) }
    /// Active : rang manuel du démon, les fils jamais déplacés à leur place par activité (comme sur Mac).
    static func activeOrdered(_ threads: [ThreadSummary]) -> [ThreadSummary] { ThreadListOrder.active(threads) }

    /// Fils visibles de la section Pinned, dans l'ordre affiché.
    static func pinned(_ shell: ShellSnapshot?, nowMs: Int64) -> [ThreadSummary] {
        pinnedOrdered((shell?.activeThreads ?? []).filter {
            $0.isSideChat != true && $0.pinned == true && ($0.snoozedUntilMs ?? 0) <= nowMs
        })
    }

    /// T3 planner(step) : Move up / Move down dans Pinned seulement (Active est trié automatiquement
    /// quand l'étagère Working est active, `activeAutoSorted`).
    static func step(_ id: String, up: Bool, in order: [String]) -> [String]? {
        guard let i = order.firstIndex(of: id) else { return nil }
        let j = up ? i - 1 : i + 1
        guard order.indices.contains(j) else { return nil }
        var next = order
        next.swapAt(i, j)
        return next
    }

    /// T3 threadDragAction : libellé d'un déplacement entre sections.
    static func dragAction(from source: Section, to destination: Section) -> String? {
        if destination == .snoozed { return nil }
        if destination == .settled { return source == .settled ? nil : "Settle" }
        if source == destination { return "Reorder" }
        if destination == .pinned { return "Pin" }
        if source == .pinned { return "Unpin" }
        if source == .settled { return "Unsettle" }
        return "Unsnooze"
    }

    /// T3 moveThread : applique un déplacement (section, place dans Pinned).
    @MainActor
    static func move(store: FondationStoreViewModel, thread: ThreadSummary, from source: Section,
                     to destination: Section, pinnedOrder: [String]? = nil) async -> Bool {
        switch destination {
        case .pinned:
            if source == .settled { await store.settleThread(thread.id, settled: false) }
            if source == .snoozed { await store.snoozeThread(thread.id, until: nil) }
            if source != .pinned { await store.updateThread(threadId: thread.id, pinned: true) }
            if let order = pinnedOrder { return await store.reorderThreads(section: "pinned", threadIds: order) }
            return true
        case .active:
            switch source {
            case .pinned: await store.updateThread(threadId: thread.id, pinned: false)
            case .snoozed: await store.snoozeThread(thread.id, until: nil)
            case .settled: await store.settleThread(thread.id, settled: false)
            case .active: break
            }
            return true
        case .settled:
            await store.settleThread(thread.id)
            return true
        case .snoozed:
            return false
        }
    }
}

// MARK: - Issues liées (T3 thread.issues, badge « Open issue <clé> »)

@MainActor
@Observable
final class MobileThreadIssueLinks {
    static let shared = MobileThreadIssueLinks()
    struct Link: Decodable, Equatable, Hashable {
        let thread_id: String
        let url: String
        let number: UInt64?
        /// T3 displayKey : « #7 » pour un dépôt GitHub, sinon la fin de l'adresse.
        var displayKey: String {
            if let number { return "#\(number)" }
            return url.split(separator: "/").last.map(String.init) ?? url
        }
    }
    private(set) var byThread: [String: [Link]] = [:]

    func refresh(baseURL: URL) async {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/thread-links"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "kind", value: "issue")]
        guard let url = comps?.url, let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let links = try? JSONDecoder().decode([Link].self, from: data) else { return }
        var out: [String: [Link]] = [:]
        for l in links where !(out[l.thread_id]?.contains(l) ?? false) { out[l.thread_id, default: []].append(l) }
        if out != byThread { byThread = out }
    }

    /// T3 issueBadgeLabel.
    static func label(_ links: [Link]) -> String? {
        if links.count == 1, let first = links.first { return "Open issue \(first.displayKey)" }
        if links.count > 1 { return "\(links.count) linked issues" }
        return nil
    }
}

/// Feuille d'une issue ouverte depuis la pastille d'une ligne (T3 StackActions.push("Issue")).
struct MobileThreadAIssueTarget: Identifiable {
    let projectId: String
    let projectName: String
    let link: MobileThreadIssueLinks.Link
    var id: String { "\(projectId)|\(link.url)" }

    var aggregated: AggregatedIssue? {
        let json: [String: Any] = ["project_id": projectId, "project_name": projectName, "number": link.number ?? 0,
                                   "title": link.displayKey, "state": "open", "author": "", "labels": [String](),
                                   "url": link.url, "updated_at": ""]
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(AggregatedIssue.self, from: data)
    }
}

/// Pastille d'issue sur la ligne bas d'une ligne de fil (à côté de la pastille PR).
struct MobileThreadAIssueChip: View {
    let links: [MobileThreadIssueLinks.Link]
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "smallcircle.filled.circle").font(.system(size: 12))
            Text(links.count == 1 ? (links.first?.displayKey ?? "") : "\(links.count)").font(.system(size: 14).monospacedDigit())
        }
        .foregroundStyle(T3M.emerald)
        .padding(.vertical, 6).padding(.horizontal, 4)
        .contentShape(Rectangle())
        .highPriorityGesture(TapGesture().onEnded { onOpen() })
        .padding(.vertical, -6).padding(.horizontal, -4)
        .accessibilityLabel(MobileThreadIssueLinks.label(links) ?? "")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Menus de ligne (T3 organize, auto-settle)

/// More > Organize (T3 organizeBase + reorderMenuItems) : Move to project…, Turn into project,
/// Arrange threads…, Move up, Move down.
struct MobileThreadAOrganizeMenu: View {
    let thread: ThreadSummary
    let canTurnIntoProject: Bool
    /// Fil de Pinned : Move up / Move down possibles (nil hors Pinned).
    let pinnedOrder: [String]?
    let showsArrange: Bool
    let onMoveToProject: () -> Void
    let onTurnIntoProject: () -> Void
    let onArrange: () -> Void
    let onReorder: ([String]) -> Void

    var body: some View {
        Menu {
            Button { onMoveToProject() } label: { Label("Move to project…", systemImage: "folder") }
                .disabled(thread.runState.isWorking)
            if canTurnIntoProject {
                Button { onTurnIntoProject() } label: { Label("Turn into project", systemImage: "folder.badge.plus") }
                    .disabled(thread.runState.isWorking)
            }
            if showsArrange {
                Button { onArrange() } label: { Label("Arrange threads…", systemImage: "line.3.horizontal") }
            }
            if let order = pinnedOrder {
                let up = MobileThreadArrange.step(thread.id, up: true, in: order)
                let down = MobileThreadArrange.step(thread.id, up: false, in: order)
                Button { if let up { onReorder(up) } } label: { Label("Move up", systemImage: "arrow.up") }
                    .disabled(up == nil)
                Button { if let down { onReorder(down) } } label: { Label("Move down", systemImage: "arrow.down") }
                    .disabled(down == nil)
            }
        } label: { Label("Organize", systemImage: "square.stack") }
    }

    /// T3 canTurnThreadIntoProject : le fil a son propre dossier, qui n'est pas déjà un projet.
    static func canTurn(_ t: ThreadSummary, shell: ShellSnapshot?) -> Bool {
        guard let wt = t.worktreePath, !wt.isEmpty else { return false }
        return !(shell?.projects.contains { $0.rootPath == wt } ?? false)
    }
}

/// T3 autoSettleMenuItems : « Auto-settle behavior » ▸ Follow settings / Never.
struct MobileThreadAAutoSettleMenu: View {
    let thread: ThreadSummary
    let onSet: (Bool) -> Void

    var body: some View {
        let never = thread.autoSettleDisabledAtMs != nil
        Menu {
            Button { onSet(false) } label: {
                if !never { Label("Follow settings", systemImage: "checkmark") } else { Text("Follow settings") }
            }
            Button { onSet(true) } label: {
                if never { Label("Never", systemImage: "checkmark") } else { Text("Never") }
            }
        } label: { Label("Auto-settle behavior", systemImage: "timer") }
    }
}

enum MobileThreadATurnIntoProject {
    /// T3 turnThreadIntoProject : POST /api/shell/threads/{id}/turn-into-project ; message du démon en cas d'échec.
    @MainActor
    static func run(store: FondationStoreViewModel, threadId: String) async -> String? {
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/shell/threads/\(threadId)/turn-into-project"))
        req.httpMethod = "POST"
        guard let (data, resp) = try? await URLSession.shared.data(for: req), let http = resp as? HTTPURLResponse else {
            return "The environment did not answer."
        }
        await store.refreshShell()
        if (200..<300).contains(http.statusCode) { return nil }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "An error occurred." : text
    }
}

// MARK: - Dossiers de projet (Boring sidebar, ThreadListV2ProjectFolderHeader)

enum MobileThreadAFolders {
    static let previewCount = 6

    struct Folder: Identifiable {
        let project: Project
        let rows: [MobileListRowData]
        var id: String { project.id }
    }

    @MainActor
    static func folders(_ rows: [MobileListRowData], shell: ShellSnapshot?, settled: [ThreadSummary]) -> [Folder] {
        let order = MobileProjectOrder.byActivity(shell, settled: settled)
        return order.compactMap { p in
            let members = rows.filter { $0.thread.projectId == p.id }
            return members.isEmpty ? nil : Folder(project: p, rows: members)
        }
    }

    /// T3 resolveProjectFolderDot : attention > failed > unread (Done) > working.
    static func dot(_ rows: [MobileListRowData]) -> (label: String, color: Color)? {
        var failed = false, done = false, working = false
        for r in rows {
            let t = r.thread
            if t.pendingApprovals > 0 || t.runState.isAwaitingInput || t.runState.isPausedLimit { return ("needs you", T3M.warning) }
            if t.runState.kind == "failed" || t.runState.kind == "error" { failed = true }
            else if r.status?.label == "Done" { done = true }
            else if t.runState.isWorking { working = true }
        }
        if failed { return ("failed", T3M.danger) }
        if done { return ("done", T3M.emerald) }
        if working { return ("working", T3M.sky) }
        return nil
    }
}

@MainActor
@Observable
final class MobileThreadAFolderState {
    static let shared = MobileThreadAFolderState()
    private(set) var collapsed: Set<String>
    private(set) var showAll: Set<String> = []
    private let key = "fondation.mobile.folders.collapsed"

    init() { collapsed = Set(UserDefaults.standard.stringArray(forKey: "fondation.mobile.folders.collapsed") ?? []) }

    func toggle(_ id: String) {
        if collapsed.contains(id) { collapsed.remove(id) } else { collapsed.insert(id) }
        UserDefaults.standard.set(Array(collapsed), forKey: key)
    }

    func toggleShowAll(_ id: String) {
        if showAll.contains(id) { showAll.remove(id) } else { showAll.insert(id) }
    }
}

struct MobileThreadAFolderHeader: View {
    let project: Project
    let collapsed: Bool
    let hiddenCount: Int
    let dot: (label: String, color: Color)?
    let onToggle: () -> Void
    let onNewThread: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 8) {
                    MobileScreensProjectIcon(projectId: project.id, name: project.name, size: 20)
                    Text(project.name).font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let dot { Circle().fill(dot.color).frame(width: 6, height: 6) }
                    if collapsed && hiddenCount > 0 {
                        Text("\(hiddenCount)").font(.system(size: 12).monospacedDigit()).foregroundStyle(T3M.muted)
                    }
                }
                .frame(minHeight: 40)
                .padding(.trailing, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(dot.map { "\(project.name), \($0.label)" } ?? project.name)
            .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
            Button(action: onNewThread) {
                Image(systemName: "plus").font(.system(size: 14)).foregroundStyle(T3M.muted)
                    .frame(width: 32, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New thread in \(project.name)")
        }
        .padding(.leading, 20).padding(.trailing, 12)
        .padding(.top, 8)
    }
}

struct MobileThreadAFolderMoreRow: View {
    let hiddenCount: Int
    let onPress: () -> Void

    var body: some View {
        let label = hiddenCount > 0 ? "Show \(hiddenCount) more" : "Show less"
        Button(action: onPress) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.down").font(.system(size: 13)).foregroundStyle(T3M.muted)
                    .rotationEffect(.degrees(hiddenCount == 0 ? 180 : 0))
                Text(label).font(.system(size: 14)).foregroundStyle(T3M.muted)
            }
            .frame(minHeight: 36)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 45)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - Feuille Arrange threads (ThreadArrangementSheet.tsx)

struct MobileThreadArrangementSheet: View {
    @Bindable var store: FondationStoreViewModel
    let onClose: () -> Void

    static let settledInitial = 10
    static let settledPage = 25
    private let rowHeight: CGFloat = 56
    private let headerHeight: CGFloat = 44

    @State private var expandedSnoozed = false
    @State private var expandedSettled = false
    @State private var settledVisible = Self.settledInitial
    @State private var older: [ThreadSummary] = []
    @State private var olderLoading = false
    @State private var olderFailed = false
    @State private var drag: Drag?
    @State private var busy = false
    @State private var failure: String?

    struct Row: Identifiable {
        enum Kind { case header, thread(ThreadSummary), more }
        let id: String
        let section: MobileThreadArrange.Section
        let kind: Kind
        let offset: CGFloat
        let height: CGFloat
        var thread: ThreadSummary? { if case .thread(let t) = kind { return t } else { return nil } }
    }

    struct Destination: Equatable {
        let section: MobileThreadArrange.Section
        let targetId: String?
        let after: Bool
    }

    struct Drag {
        let thread: ThreadSummary
        let source: MobileThreadArrange.Section
        let sourceOffset: CGFloat
        var y: CGFloat
        var destination: Destination?
    }

    private var nowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private var sections: (pinned: [ThreadSummary], active: [ThreadSummary], snoozed: [ThreadSummary], settled: [ThreadSummary]) {
        let now = nowMs
        let all = (store.shell?.activeThreads ?? []).filter { $0.isSideChat != true }
        let snoozed = all.filter { ($0.snoozedUntilMs ?? 0) > now }.sorted { ($0.snoozedUntilMs ?? 0) < ($1.snoozedUntilMs ?? 0) }
        let awake = all.filter { ($0.snoozedUntilMs ?? 0) <= now }
        var base = store.settledThreads
        #if DEBUG
        // Test hook: only the first N settled threads count as loaded, so "Show more" pages older ones.
        if let n = Int(UserDefaults.standard.string(forKey: "FONDATION_TEST_SETTLED_LOADED") ?? "") { base = Array(base.prefix(n)) }
        #endif
        var seen = Set<String>()
        let settled = (base + older).filter { seen.insert($0.id).inserted }
        return (MobileThreadArrange.pinnedOrdered(awake.filter { $0.pinned == true }),
                MobileThreadArrange.activeOrdered(awake.filter { $0.pinned != true }), snoozed, settled)
    }

    private var settledCount: Int { max(Int(store.shell?.settledCount ?? 0), sections.settled.count) }

    private var rows: [Row] {
        let s = sections
        var out: [Row] = []
        var offset: CGFloat = 0
        func add(_ id: String, _ section: MobileThreadArrange.Section, _ kind: Row.Kind, _ h: CGFloat) {
            out.append(Row(id: id, section: section, kind: kind, offset: offset, height: h)); offset += h
        }
        for section in [MobileThreadArrange.Section.pinned, .active, .snoozed, .settled] {
            let list: [ThreadSummary]
            switch section {
            case .pinned: list = s.pinned
            case .active: list = s.active
            case .snoozed: list = s.snoozed
            case .settled: list = Array(s.settled.prefix(settledVisible))
            }
            if section == .snoozed && s.snoozed.isEmpty { continue }
            add(section.rawValue, section, .header, headerHeight)
            if section == .snoozed && !expandedSnoozed { continue }
            if section == .settled && !expandedSettled { continue }
            for t in list { add("t:\(t.id)", section, .thread(t), rowHeight) }
            if section == .settled && settledCount > list.count { add("settled-more", section, .more, rowHeight) }
        }
        return out
    }

    var body: some View {
        let rows = self.rows
        let total = (rows.last.map { $0.offset + $0.height } ?? 0)
        VStack(alignment: .leading, spacing: 0) {
            header
            Text("Drag to reorder, pin, or settle. Changes save when you drop.")
                .font(.system(size: 14)).foregroundStyle(T3M.muted)
                .padding(.horizontal, 20).padding(.bottom, 12)
            ScrollView {
                ZStack(alignment: .topLeading) {
                    ForEach(rows) { row in
                        rowView(row, rows: rows)
                            .frame(height: row.height)
                            .offset(y: row.offset + gapShift(row, rows: rows))
                            .opacity(drag?.thread.id == row.thread?.id && row.thread != nil ? 0 : 1)
                            .animation(.easeOut(duration: 0.16), value: drag?.destination)
                    }
                    if let drag { preview(drag) }
                }
                .frame(height: total, alignment: .top)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .coordinateSpace(name: "arrange")
            }
            .scrollDisabled(drag != nil)
        }
        .background(T3M.screen.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .alert("Could not move thread", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure ?? "") }
        .task(id: expandedSettled) { if expandedSettled { await growOlder() } }
    }

    private var header: some View {
        HStack {
            Text("Arrange threads").font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(T3M.fg)
                    .frame(width: 36, height: 36)
                    .background(T3M.card, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close arrange threads")
        }
        .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 8)
    }

    @ViewBuilder
    private func rowView(_ row: Row, rows: [Row]) -> some View {
        switch row.kind {
        case .header:
            let s = sections
            let count: Int = switch row.section {
            case .pinned: s.pinned.count
            case .active: s.active.count
            case .snoozed: s.snoozed.count
            case .settled: settledCount
            }
            let label = "\(row.section.rawValue.capitalized) (\(count))"
            Button {
                if row.section == .snoozed { expandedSnoozed.toggle() }
                if row.section == .settled { expandedSettled.toggle() }
            } label: {
                Text(label).font(.system(size: 14, weight: .semibold)).foregroundStyle(T3M.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(row.section == .pinned || row.section == .active)
            .padding(.horizontal, 20)
            .overlay(alignment: .bottom) { Rectangle().fill(T3M.border.opacity(0.6)).frame(height: 1) }
        case .more:
            let hidden = settledCount - min(settledVisible, sections.settled.count)
            Button { Task { await showMore() } } label: {
                Text(olderLoading ? "Loading" : olderFailed ? "Could not load older threads. Retry"
                     : "Show more (\(hidden) settled hidden)")
                    .font(.system(size: 14)).foregroundStyle(T3M.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(olderLoading)
            .padding(.horizontal, 20)
            .overlay(alignment: .bottom) { Rectangle().fill(T3M.border.opacity(0.6)).frame(height: 1) }
        case .thread(let t):
            HStack(spacing: 8) {
                Text(t.title).font(.system(size: 16)).foregroundStyle(T3M.fg).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                handle(t, row: row, rows: rows)
            }
            .padding(.leading, 20).padding(.trailing, 8)
            .overlay(alignment: .bottom) { Rectangle().fill(T3M.border.opacity(0.6)).frame(height: 1) }
        }
    }

    private func pinnedIds() -> [String] { sections.pinned.map(\.id) }

    @ViewBuilder
    private func handle(_ t: ThreadSummary, row: Row, rows: [Row]) -> some View {
        let order = pinnedIds()
        let up = row.section == .pinned ? MobileThreadArrange.step(t.id, up: true, in: order) : nil
        let down = row.section == .pinned ? MobileThreadArrange.step(t.id, up: false, in: order) : nil
        let moves: [(MobileThreadArrange.Section, String)] = [MobileThreadArrange.Section.pinned, .active, .settled].compactMap { dest in
            guard dest != row.section, let label = MobileThreadArrange.dragAction(from: row.section, to: dest) else { return nil }
            return (dest, label)
        }
        Image(systemName: "line.3.horizontal").font(.system(size: 20)).foregroundStyle(T3M.muted)
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
            .opacity(busy ? 0.3 : 1)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("arrange"))
                .onChanged { v in dragChanged(t, row: row, y: v.location.y, rows: rows) }
                .onEnded { _ in dragEnded() }, including: busy ? .none : .all)
            .accessibilityElement()
            .accessibilityLabel("Reorder \(t.title)")
            .accessibilityHint("Move up and Move down reorder within this section. Other actions move between sections.")
            .accessibilityAddTraits(.allowsDirectInteraction)
            .accessibilityAdjustableAction { direction in
                guard !busy else { return }
                if direction == .decrement, let up { reorder(up) }
                if direction == .increment, let down { reorder(down) }
            }
            .accessibilityActions {
                ForEach(moves, id: \.1) { dest, label in
                    Button(label) { perform(t, from: row.section, to: Destination(section: dest, targetId: nil, after: false)) }
                }
                if let up { Button("Move up") { reorder(up) } }
                if let down { Button("Move down") { reorder(down) } }
            }
    }

    private func preview(_ d: Drag) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(d.thread.title).font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.fg)
                .lineLimit(d.destination != nil ? 1 : 2)
            if let dest = d.destination, let label = MobileThreadArrange.dragAction(from: d.source, to: dest.section) {
                Text(label).font(.system(size: 12)).foregroundStyle(T3M.muted)
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .leading)
        .background(T3M.screen, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(T3M.border, lineWidth: 1))
        .padding(.horizontal, 20)
        .offset(y: max(0, d.y - rowHeight / 2))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: Glisser-déposer

    private func insertionOffset(_ d: Drag, rows: [Row]) -> CGFloat? {
        guard let dest = d.destination else { return nil }
        let key = dest.targetId.map { "t:\($0)" } ?? dest.section.rawValue
        guard let target = rows.first(where: { $0.section == dest.section && $0.id == key }) else { return nil }
        return target.offset + (target.thread == nil || dest.after ? target.height : 0)
    }

    /// T3 threadDragGapOffset : les lignes entre la source et le point d'insertion se décalent.
    private func gapShift(_ row: Row, rows: [Row]) -> CGFloat {
        guard let d = drag, let ins = insertionOffset(d, rows: rows) else { return 0 }
        let src = d.sourceOffset
        if src < ins, row.offset > src, row.offset < ins { return -rowHeight }
        if ins <= src, row.offset >= ins, row.offset < src { return rowHeight }
        return 0
    }

    private func destination(y: CGFloat, source: MobileThreadArrange.Section, thread: ThreadSummary, rows: [Row]) -> Destination? {
        guard let target = rows.first(where: { y < $0.offset + $0.height }) ?? rows.last, y >= 0 else { return nil }
        switch target.section {
        case .snoozed: return nil
        case .settled, .active:
            // Active est trié automatiquement (étagère Working) : on y entre sans place précise.
            return source != target.section ? Destination(section: target.section, targetId: nil, after: false) : nil
        case .pinned:
            let after = target.thread != nil && y >= target.offset + target.height / 2
            let dest = Destination(section: .pinned, targetId: target.thread?.id, after: after)
            if source == .pinned, pinnedOrder(after: dest, moving: thread.id) == pinnedIds() { return nil }
            return dest
        }
    }

    private func pinnedOrder(after dest: Destination, moving id: String) -> [String] {
        var order = pinnedIds().filter { $0 != id }
        if let target = dest.targetId, let i = order.firstIndex(of: target) {
            order.insert(id, at: dest.after ? i + 1 : i)
        } else {
            order.insert(id, at: 0)
        }
        return order
    }

    private func dragChanged(_ t: ThreadSummary, row: Row, y: CGFloat, rows: [Row]) {
        if drag == nil { drag = Drag(thread: t, source: row.section, sourceOffset: row.offset, y: y, destination: nil) }
        drag?.y = y
        let dest = destination(y: y, source: row.section, thread: t, rows: rows)
        if drag?.destination != dest { drag?.destination = dest }
    }

    private func dragEnded() {
        guard let d = drag else { return }
        drag = nil
        if let dest = d.destination { perform(d.thread, from: d.source, to: dest) }
    }

    private func perform(_ t: ThreadSummary, from source: MobileThreadArrange.Section, to dest: Destination) {
        guard !busy else { return }
        busy = true
        let order = dest.section == .pinned ? pinnedOrder(after: dest, moving: t.id) : nil
        Task {
            let ok = await MobileThreadArrange.move(store: store, thread: t, from: source, to: dest.section, pinnedOrder: order)
            if dest.section == .settled || source == .settled { await store.refreshSettledThreads() }
            if !ok { failure = "The environment did not accept the new order." }
            busy = false
        }
    }

    private func reorder(_ order: [String]) {
        guard !busy else { return }
        busy = true
        Task {
            if !(await store.reorderThreads(section: "pinned", threadIds: order)) { failure = "The environment did not accept the new order." }
            busy = false
        }
    }

    // MARK: Fils réglés plus anciens (olderSettledShelf)

    /// T3 useOlderSettledShelfGrowth : à l'ouverture, charge ce qui manque pour remplir la page visible.
    private func growOlder() async {
        let listed = sections.settled.count
        if listed < settledVisible && listed < settledCount && !olderFailed { _ = await loadOlder() }
    }

    private func loadOlder() async -> Bool {
        guard !olderLoading else { return false }
        olderLoading = true
        defer { olderLoading = false }
        let offset = sections.settled.count
        guard let page = await store.fetchSettledPage(offset: offset, limit: Self.settledPage) else {
            olderFailed = true
            return false
        }
        olderFailed = false
        older += page
        return true
    }

    /// T3 showMoreOlderSettled : charge la page suivante si besoin, puis montre 25 fils de plus.
    private func showMore() async {
        let listed = sections.settled.count
        if settledVisible + Self.settledPage > listed && listed < settledCount {
            guard await loadOlder() else { return }
        }
        settledVisible += Self.settledPage
    }
}
