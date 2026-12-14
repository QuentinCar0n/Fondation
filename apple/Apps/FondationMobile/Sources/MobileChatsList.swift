import SwiftUI
import UIKit
import FondationKit

// Chats tab, T3 iOS parity (area ios-lists).
// Sources: features/home/HomeScreen.tsx, home/ThreadListFilters.tsx, home/ThreadUndoNotice.tsx,
// threads/thread-list-v2-items.tsx, threads/ThreadListSelectionBar.tsx, threads/CustomSnoozeSheet.tsx,
// client-runtime threadRowLayout.ts (MOBILE_DEFAULT_STORED_LAYOUT) and state/threadSettled.ts (snooze presets).

// MARK: - Read state ("Done" = unread finished turn, as T3's DONE_STATUS_LABEL)

/// Last event seq the user has seen per thread. A completed thread whose seq moved past it shows "Done".
@MainActor
final class MobileThreadVisits {
    static let shared = MobileThreadVisits()
    private let key = "fondation.mobile.visitedSeq"
    private var seen: [String: UInt64]

    private init() {
        seen = (UserDefaults.standard.dictionary(forKey: key) as? [String: NSNumber])?.mapValues { $0.uint64Value } ?? [:]
    }

    func isUnread(_ t: ThreadSummary) -> Bool { t.lastSeq > (seen[t.id] ?? 0) }

    func markVisited(_ t: ThreadSummary) { set(t.id, t.lastSeq) }
    /// T3 "Mark unread": forget the visit so the next finished turn reads as new.
    func markUnread(_ id: String) { set(id, 0) }

    private func set(_ id: String, _ seq: UInt64) {
        seen[id] = seq
        UserDefaults.standard.set(seen.mapValues { NSNumber(value: $0) }, forKey: key)
    }
}

// MARK: - Snooze presets (DEFAULT_SNOOZE_PRESETS + snoozePresetLabel)

struct MobileSnoozePreset: Identifiable {
    let id: String
    let label: String
    let whenLabel: String
    let until: Date

    /// "In 1 hour", "In 3 hours", "This evening" (18:00), "Tomorrow" (09:00), "Next week" (Monday 09:00); soonest first.
    static func defaults(now: Date = Date()) -> [MobileSnoozePreset] {
        let cal = Calendar.current
        let time = DateFormatter()
        time.timeStyle = .short
        time.dateStyle = .none
        let weekday = DateFormatter()
        weekday.setLocalizedDateFormatFromTemplate("EEE")
        func at(daysAhead: Int, hour: Int) -> Date? {
            guard let day = cal.date(byAdding: .day, value: daysAhead, to: now) else { return nil }
            return cal.date(bySettingHour: hour, minute: 0, second: 0, of: day)
        }
        var out: [MobileSnoozePreset] = []
        for minutes in [60, 180] {
            let wake = now.addingTimeInterval(TimeInterval(minutes * 60))
            let hours = minutes / 60
            let sameDay = cal.isDate(wake, inSameDayAs: now)
            out.append(.init(id: "after:\(minutes)", label: hours == 1 ? "In 1 hour" : "In \(hours) hours",
                             whenLabel: sameDay ? time.string(from: wake) : "\(weekday.string(from: wake)) \(time.string(from: wake))",
                             until: wake))
        }
        if let wake = at(daysAhead: 0, hour: 18), wake > now {
            out.append(.init(id: "at:today:18:00", label: "This evening", whenLabel: time.string(from: wake), until: wake))
        }
        if let wake = at(daysAhead: 1, hour: 9) {
            out.append(.init(id: "at:tomorrow:09:00", label: "Tomorrow", whenLabel: time.string(from: wake), until: wake))
        }
        // Monday: (2 - weekday + 7) % 7, or 7 when today is Monday. A Monday that is tomorrow reads "Tomorrow" (dropped as duplicate).
        let wd = cal.component(.weekday, from: now)
        let ahead = ((2 - wd + 7) % 7 == 0) ? 7 : (2 - wd + 7) % 7
        if ahead > 1, let wake = at(daysAhead: ahead, hour: 9) {
            out.append(.init(id: "at:monday:09:00", label: "Next week", whenLabel: "\(weekday.string(from: wake)) \(time.string(from: wake))", until: wake))
        }
        // Debug (captures): the first preset already expired, as when the menu stayed open past its time.
        if MobileListsDebug.flag("FONDATION_SNOOZE_EXPIRED"), !out.isEmpty {
            out[0] = .init(id: out[0].id, label: out[0].label, whenLabel: out[0].whenLabel, until: now.addingTimeInterval(-60))
        }
        var seenMinute = Set<Int>()
        return out.sorted { $0.until < $1.until }.filter { seenMinute.insert(Int($0.until.timeIntervalSince1970 / 60)).inserted }
    }
}

// MARK: - Row model

/// Row status (STATUS_LABEL_BY_STATUS, thread-list-v2-items.tsx). "Done" only while the finished turn is unread.
struct MobileListStatus: Equatable {
    let label: String
    let symbol: String
    let color: Color
    /// Working / Setting up: start of the run for the live timer ("Working 3m").
    var timerStartMs: Int64? = nil

    static func of(_ t: ThreadSummary, unread: Bool) -> MobileListStatus? {
        let k = t.runState.kind
        if t.pendingApprovals > 0 { return .init(label: "Approval", symbol: "exclamationmark.shield", color: T3M.warning) }
        if t.runState.isAwaitingInput { return .init(label: "Input", symbol: "questionmark.bubble", color: T3M.indigo) }
        if k == "starting" { return .init(label: "Setting up", symbol: "circle.dashed", color: T3M.sky, timerStartMs: t.runState.startedAtMs) }
        if t.runState.isWorking { return .init(label: "Working", symbol: "circle.dashed", color: T3M.sky, timerStartMs: t.runState.startedAtMs) }
        if t.runState.isPausedLimit { return .init(label: "Limited", symbol: "exclamationmark.circle", color: T3M.warning) }
        if k == "failed" || k == "error" { return .init(label: "Failed", symbol: "exclamationmark.circle", color: T3M.danger) }
        if unread && k == "completed" { return .init(label: "Done", symbol: "checkmark.circle", color: T3M.emerald) }
        // T3 "woke" : snooze échu, pas encore effacé (Dismiss Woke notification).
        if let until = t.snoozedUntilMs, until <= Int64(Date().timeIntervalSince1970 * 1000) {
            return .init(label: "Woke", symbol: "alarm", color: T3M.sky)
        }
        return nil
    }
}

enum MobileListShelf: Equatable { case active, working, snoozed, settled }

struct MobileListRowData: Identifiable, Equatable {
    let thread: ThreadSummary
    let projectName: String?
    let status: MobileListStatus?
    let shelf: MobileListShelf
    /// Failed / limited run error, shown on the line under the title (ThreadRowLines `error`).
    let error: String?
    /// Linked pull request number on the thread's branch (bottom line "pullRequest" item).
    let pullRequest: UInt64?
    let pullRequestState: String?
    let timeLabel: String
    /// Title lines (1 or 2) and fixed row height, measured once outside the row body so the list
    /// cell keeps a constant height (nil on iPad, where the list width is not the screen width).
    var titleLines = 2
    var rowHeight: CGFloat?
    /// [threads-A] Issues liées (T3 thread.issues) : pastille « Open issue #7 ».
    var issues: [MobileThreadIssueLinks.Link] = []
    var id: String { thread.id }

    var accessibilityLabel: String {
        var parts = [thread.title]
        if let s = status { parts.append(s.label) } else { parts.append(timeLabel) }
        return parts.joined(separator: ", ")
    }
}

/// Row height measured with UIKit text metrics, cached per title: the row body never sizes itself.
@MainActor
enum MobileRowMetrics {
    private static var widthCache: [String: CGFloat] = [:]
    private static let titleFont = UIFont.systemFont(ofSize: 17)
    private static let trailingFont = UIFont.systemFont(ofSize: 15, weight: .bold)

    private static func width(_ text: String, _ font: UIFont) -> CGFloat {
        let key = "\(font.pointSize)|\(font.fontName)|\(text)"
        if let w = widthCache[key] { return w }
        if widthCache.count > 4000 { widthCache.removeAll() }
        let w = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        widthCache[key] = w
        return w
    }

    static func apply(_ data: inout MobileListRowData) {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        let t = data.thread
        // Screen width minus 20 pt padding each side, 20 pt badge and 8 pt spacing.
        var available = UIScreen.main.bounds.width - 40 - 28
        if data.shelf == .snoozed {
            available -= 8 + 17 + width(data.timeLabel, UIFont.systemFont(ofSize: 15))
        } else if let s = data.status {
            // Working timers grow ("Working 59m"): reserve the widest form.
            let label = s.timerStartMs != nil ? "\(s.label) 59m" : s.label
            available -= 8 + 17 + width(label, trailingFont)
        } else {
            available -= 8 + width(data.timeLabel, UIFont.systemFont(ofSize: 15))
        }
        if t.pinned == true { available -= 8 + 12 }
        if t.runState.isWorking { available -= 8 + 16 }
        let lines = width(t.title, titleFont) <= available ? 1 : 2
        data.titleLines = lines
        let compact = data.shelf == .settled || data.shelf == .snoozed
        let title: CGFloat = lines == 1 ? 24 : ceil(titleFont.lineHeight * 2)
        data.rowHeight = 18 + title + (compact ? 0 : 4 + 17)
    }
}

/// Filtering and bucketing outside the row bodies: computed once per list render.
struct MobileChatsListModel {
    var active: [MobileListRowData] = []
    var working: [MobileListRowData] = []
    var snoozed: [MobileListRowData] = []
    var settled: [MobileListRowData] = []
    var settledCount = 0
    var allIds: [String] = []

    @MainActor
    init(shell: ShellSnapshot?, settled settledThreads: [ThreadSummary], pullRequests: [PullRequestSummary],
         linkedPullRequests: [String: UInt64] = [:], scope: String, query: String, messageHits: Set<String> = []) {
        var prByNumber: [UInt64: PullRequestSummary] = [:]
        for pr in pullRequests { prByNumber[pr.number] = pr }
        guard let shell else { return }
        var names: [String: String] = [:]
        for p in shell.projects { names[p.id] = p.name }
        var prByBranch: [String: PullRequestSummary] = [:]
        for pr in pullRequests where prByBranch[pr.headRef] == nil { prByBranch[pr.headRef] = pr }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let visits = MobileThreadVisits.shared
        func keep(_ t: ThreadSummary) -> Bool {
            t.isSideChat != true && (scope == "all" || t.projectId == scope)
                && (q.isEmpty || t.title.lowercased().contains(q) || (t.branch?.lowercased().contains(q) ?? false)
                    || messageHits.contains(t.id)) // [ios-screens] T3 : fils dont un message correspond
        }
        func row(_ t: ThreadSummary, _ shelf: MobileListShelf) -> MobileListRowData {
            let failed = t.runState.kind == "failed" || t.runState.kind == "error" || t.runState.isPausedLimit
            let branchPR = t.branch.flatMap { b in b == "main" || b == "master" ? nil : prByBranch[b] }
            let linked = linkedPullRequests[t.id]
            let pr = branchPR ?? linked.flatMap { prByNumber[$0] }
            let time: String
            if shelf == .snoozed, let until = t.snoozedUntilMs {
                time = T3.relative(now - (until - now)) // time left before wake, same "2h" format
            } else {
                time = T3.relative(shelf == .settled ? (t.settledAtMs ?? t.updatedAtMs) : t.updatedAtMs)
            }
            var data = MobileListRowData(
                thread: t, projectName: names[t.projectId],
                status: shelf == .settled || shelf == .snoozed ? nil : MobileListStatus.of(t, unread: visits.isUnread(t)),
                shelf: shelf,
                error: failed ? (t.runState.message?.isEmpty == false ? t.runState.message : nil) : nil,
                pullRequest: pr?.number ?? linked, pullRequestState: pr?.state, timeLabel: time)
            MobileRowMetrics.apply(&data)
            data.issues = MobileThreadIssueLinks.shared.byThread[t.id] ?? []
            return data
        }
        let visible = shell.activeThreads.filter(keep)
        // [threads-A] Pinned dans l'ordre manuel (Arrange threads, T3 pinOrderKey).
        for t in MobileThreadArrange.pinnedOrdered(visible.filter({ $0.pinned == true })) + visible.filter({ $0.pinned != true }) {
            if (t.snoozedUntilMs ?? 0) > now {
                snoozed.append(row(t, .snoozed))
            } else if t.runState.isWorking && t.pendingApprovals == 0 {
                working.append(row(t, .working))
            } else {
                active.append(row(t, .active))
            }
        }
        snoozed.sort { ($0.thread.snoozedUntilMs ?? 0) < ($1.thread.snoozedUntilMs ?? 0) }
        settled = settledThreads.filter(keep).map { row($0, .settled) }
        settledCount = q.isEmpty && scope == "all" ? max(Int(shell.settledCount), settled.count) : settled.count
        allIds = (active + working + snoozed).map(\.id)
    }
}

// MARK: - Screen

struct MobileChatsListScreen: View {
    @Bindable var store: FondationStoreViewModel
    let onOpen: (String) -> Void
    let onCompose: () -> Void
    /// [ios-screens] Barre latérale iPad (ThreadNavigationSidebar.tsx) : états vides discrets, "Fondation, Threads".
    var sidebar = false
    @State private var query = ""
    @State private var searching = false
    @State private var projectScope = "all"
    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var undo: MobileUndoNotice?
    @State private var renaming: ThreadSummary?
    @State private var renameText = ""
    @State private var customSnooze: [String]?
    private var customSnoozeShown: Binding<Bool> {
        Binding(get: { customSnooze != nil }, set: { if !$0 { customSnooze = nil } })
    }
    @State private var deleting: ThreadSummary?
    @State private var handoff: ThreadSummary?
    /// [ios-threads] T3 "move-workspace" : « Move to project… », feuille ThreadWorkspace mode project.
    @State private var moveWorkspace: ThreadSummary?
    @State private var snoozeExpired = false
    /// Swipe "Snooze" opens the T3 "Snooze until" preset menu instead of snoozing at once.
    @State private var snoozeChooser: ThreadSummary?
    /// Groupes T3 (MobileThreadGroups.swift).
    @State private var groupFolds = MobileThreadGroupFolds.shared
    @State private var groupRename: String?
    @State private var groupRenameText = ""
    @State private var newGroupFor: ThreadSummary?
    @State private var newGroupText = ""
    @State private var ungrouping: String?
    private let links = MobileThreadLinks.shared
    /// [ios-screens] Recherche dans les messages et historique (MobileScreensThreadSearch.swift).
    @State private var messageSearch = MobileThreadMessageSearch()
    @State private var searchHistory = MobileThreadSearchHistory.shared
    @State private var addEnvironment = false
    @State private var showEnvironments = false
    /// [threads-A] Feuille « Arrange threads », dossiers de projet (Boring sidebar), issue ouverte.
    @State private var arranging = false
    @State private var issueTarget: MobileThreadAIssueTarget?
    @State private var turnFailure: String?
    @State private var folderState = MobileThreadAFolderState.shared
    @State private var pending = MobilePendingTasks.shared
    @State private var discarding: MobilePendingTask?
    @State private var issueLinks = MobileThreadIssueLinks.shared
    @AppStorage("fondation.mobile.boringSidebar") private var boringSidebar = false
    @AppStorage("fondation.mobile.shelf.working") private var workingExpanded = false
    @AppStorage("fondation.mobile.shelf.snoozed") private var snoozedExpanded = false
    @AppStorage("fondation.mobile.shelf.settled.v2") private var settledExpanded = true

    var body: some View {
        let model = MobileChatsListModel(shell: store.shell, settled: store.settledThreads, pullRequests: store.pullRequests,
                                         linkedPullRequests: links.pullRequestByThread, scope: projectScope, query: query,
                                         messageHits: query.isEmpty ? [] : messageSearch.threadIds)
        // Chaîne découpée en étapes : chaque fonction est vérifiée séparément (temps de type-check Xcode 26).
        return threadDialogs(groupAlerts(bottomOverlay(chrome(list(model)), model: model)))
    }

    private func list(_ model: MobileChatsListModel) -> some View {
        List { listContent(model) }
    }

    @ViewBuilder private func listContent(_ model: MobileChatsListModel) -> some View {
        if sidebar && store.shell == nil { // [ios-screens] ThreadNavigationSidebar listEmpty
            MobileScreensSidebarListEmpty(state: store.hasAttemptedConnection && !store.isConnected ? .noEnvironment : .loading,
                                          onAddEnvironment: { addEnvironment = true })
        } else if store.shell == nil && store.hasAttemptedConnection && !store.isConnected {
            unavailableState
        } else if store.shell == nil {
            loadingState
        } else {
            filterChips
            pendingRows
            if boringSidebar {
                activeEntries(model.active.filter { $0.thread.pinned == true })
                projectFolders(model.active.filter { $0.thread.pinned != true })
            } else {
                activeEntries(model.active)
            }
            if !model.working.isEmpty {
                shelf("Working", count: model.working.count, expanded: $workingExpanded)
                if workingExpanded { rows(model.working) }
            }
            if !model.snoozed.isEmpty {
                shelf("Snoozed", count: model.snoozed.count, expanded: $snoozedExpanded)
                if snoozedExpanded { rows(model.snoozed) }
            }
            if model.settledCount > 0 {
                shelf("Settled", count: model.settledCount, expanded: $settledExpanded)
                if settledExpanded { rows(model.settled) }
            }
            if model.active.isEmpty && model.working.isEmpty && model.snoozed.isEmpty && model.settledCount == 0 {
                emptyState
            }
        }
    }

    /// [ios-screens] T3 deriveHomeEmptyState : environnement injoignable sans instantané,
    /// bouton "Add environment" (showsAddEnvironment) sous le message.
    private var unavailableState: some View {
        let message: String = store.lastError ?? "The saved environment is offline. Check the URL or start the environment, then retry."
        return VStack(spacing: 8) {
            Text("Environment unavailable").font(.system(size: 18, weight: .bold)).foregroundStyle(T3M.fg)
            Text(message)
                .font(.system(size: 14)).foregroundStyle(T3M.muted)
                .multilineTextAlignment(.center)
            Button("Add environment") { addEnvironment = true }
                .buttonStyle(.bordered).padding(.top, 12)
        }
        .padding(.horizontal, 50)
        .frame(maxWidth: .infinity).padding(.top, 230)
        .listRowBackground(Color.clear).listRowSeparator(.hidden)
    }

    private var loadingState: some View {
        VStack(spacing: 8) {
            Text("Loading environments").font(.system(size: 18, weight: .bold)).foregroundStyle(T3M.fg)
            Text("Checking saved environments on this device.").font(.system(size: 14)).foregroundStyle(T3M.muted)
                .multilineTextAlignment(.center)
            ProgressView().padding(.top, 20)
        }
        .padding(.horizontal, 50)
        .frame(maxWidth: .infinity).padding(.top, 230)
        .listRowBackground(Color.clear).listRowSeparator(.hidden)
    }

    private func chrome<V: View>(_ content: V) -> some View {
        content
            .listStyle(.plain)
            .mobileTopEdgeEffectHidden()
            .scrollContentBackground(.hidden)
            .background(T3M.screen.ignoresSafeArea())
            .environment(\.defaultMinListRowHeight, 1)
            .mobileSearch(text: $query, isPresented: $searching, prompt: sidebar ? "Search" : "Search threads")
            .sheet(isPresented: $addEnvironment) { MobileAddEnvironmentSheet(store: store) }
            .sheet(isPresented: $showEnvironments) { environmentsSheet }
            .onSubmit(of: .search) { searchHistory.remember(query) }
            // T3 cancelSearch : la requête est retenue au moment où la recherche se ferme (Close vide le champ).
            .onChange(of: query) { old, new in queryChanged(old: old, new: new) }
            .onChange(of: searching) { _, on in if !on { searchHistory.remember(query) } }
            .task(id: query) { await messageSearch.run(query, base: store.baseURL) }
            .refreshable { await refreshAll() }
            .task(id: store.shell?.activeThreads.count) {
                await links.refresh(baseURL: store.baseURL)
                await issueLinks.refresh(baseURL: store.baseURL) // [threads-A]
            }
            .task(id: store.isConnected) { await pending.flush(store: store) } // [threads-A] boîte d'envoi
            .alert(discarding?.kind == .draft ? "Discard draft?" : "Delete pending task?",
                   isPresented: Binding(get: { discarding != nil }, set: { if !$0 { discarding = nil } })) {
                Button("Cancel", role: .cancel) { discarding = nil }
                Button(discarding?.kind == .draft ? "Discard" : "Delete", role: .destructive) {
                    if let t = discarding { pending.remove(t.key) }
                    discarding = nil
                }
            } message: {
                if let t = discarding {
                    Text(t.kind == .draft ? "“\(t.title)” will be removed."
                         : "“\(t.title)” has not been sent yet and will be removed from the outbox.")
                }
            }
            .fullScreenCover(isPresented: $arranging) { MobileThreadArrangementSheet(store: store) { arranging = false } }
            .sheet(item: $issueTarget) { target in issueSheet(target) }
            .alert("Could not turn thread into project", isPresented: Binding(get: { turnFailure != nil }, set: { if !$0 { turnFailure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(turnFailure ?? "") }
            .onAppear {
                #if DEBUG
                if UserDefaults.standard.string(forKey: "FONDATION_OPEN_ARRANGE") == "1" { arranging = true }
                #endif
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(T3M.screen, for: .navigationBar)
            .toolbar { listToolbar }
    }

    private var environmentsSheet: some View {
        NavigationStack {
            MobileEnvironmentsScreen(store: store)
                .navigationTitle("Environments").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { showEnvironments = false } } }
        }
    }

    private func queryChanged(old: String, new: String) {
        if new.isEmpty && !old.isEmpty && !searching { searchHistory.remember(old) }
    }

    private func refreshAll() async {
        await store.refreshShell(); await store.refreshSettledThreads(); await links.refresh(baseURL: store.baseURL)
        await issueLinks.refresh(baseURL: store.baseURL)
    }

    // MARK: [threads-A] Tâches non envoyées (ThreadListV2PendingTaskRow)

    @ViewBuilder
    private var pendingRows: some View {
        let tasks = pending.listed.filter { projectScope == "all" || $0.projectId == projectScope }
        if !tasks.isEmpty && query.isEmpty {
            MobilePendingDivider()
                .listRowInsets(EdgeInsets()).listRowBackground(T3M.screen).listRowSeparator(.hidden)
            ForEach(tasks) { task in
                let name = store.shell?.projects.first { $0.id == task.projectId }?.name
                let verb = task.kind == .draft ? "Discard" : "Delete"
                Button {
                    // T3 openPendingTask : le brouillon (ou la tâche) s'ouvre dans le composer de nouveau fil.
                    if task.kind == .queued { pending.remove(task.key); pending.saveDraft(projectId: task.projectId, text: task.text) }
                    NotificationCenter.default.post(name: .mobileScreensProjectAdded, object: task.projectId)
                } label: { MobilePendingTaskRow(task: task, projectName: name) }
                .buttonStyle(MobileRowPressStyle())
                .listRowInsets(EdgeInsets()).listRowBackground(T3M.screen)
                .listRowSeparator(.visible, edges: .bottom).listRowSeparatorTint(T3M.border)
                .accessibilityLabel(task.title)
                .accessibilityHint(task.kind == .draft ? "Opens the draft in the new task composer. Swipe left to discard."
                                   : "Sends when the environment reconnects. Opens the task for editing. Swipe left to delete.")
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) { discarding = task } label: { Label(verb, systemImage: "trash") }
                        .accessibilityLabel("\(verb) \(task.title)")
                }
                .contextMenu {
                    Button(role: .destructive) { discarding = task } label: { Label(verb, systemImage: "trash") }
                }
            }
        }
    }

    // MARK: [threads-A] Dossiers de projet, issue liée

    @ViewBuilder
    private func projectFolders(_ items: [MobileListRowData]) -> some View {
        ForEach(MobileThreadAFolders.folders(items, shell: store.shell, settled: store.settledThreads)) { folder in
            let collapsed = folderState.collapsed.contains(folder.id)
            let showAll = folderState.showAll.contains(folder.id)
            let preview = collapsed ? 0 : MobileThreadAFolders.previewCount
            let shown = collapsed ? [] : (showAll ? folder.rows : Array(folder.rows.prefix(preview)))
            let hidden = Array(folder.rows.dropFirst(shown.count))
            MobileThreadAFolderHeader(
                project: folder.project, collapsed: collapsed, hiddenCount: hidden.count,
                dot: collapsed ? MobileThreadAFolders.dot(hidden) : (hidden.isEmpty ? nil : MobileThreadAFolders.dot(hidden)),
                onToggle: { withAnimation(.snappy(duration: 0.2)) { folderState.toggle(folder.id) } },
                onNewThread: {
                    // T3 onNewThreadInProject : brouillon dans ce projet (même route que « projet ajouté »).
                    NotificationCenter.default.post(name: .mobileScreensProjectAdded, object: folder.project.id)
                })
            .listRowInsets(EdgeInsets())
            .listRowBackground(T3M.screen)
            .listRowSeparator(.hidden)
            rows(shown)
            if !collapsed && (hidden.count > 0 || (showAll && folder.rows.count > preview)) {
                MobileThreadAFolderMoreRow(hiddenCount: hidden.count) { folderState.toggleShowAll(folder.id) }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(T3M.screen)
                    .listRowSeparator(.hidden)
            }
        }
    }

    private func openIssues(_ row: MobileListRowData) {
        // T3 handleOpenIssues : une issue ouvre son écran, plusieurs ouvrent le fil.
        if row.issues.count == 1, let link = row.issues.first {
            let name = store.shell?.projects.first { $0.id == row.thread.projectId }?.name ?? "No project"
            issueTarget = MobileThreadAIssueTarget(projectId: row.thread.projectId, projectName: name, link: link)
        } else {
            MobileThreadVisits.shared.markVisited(row.thread)
            onOpen(row.thread.id)
        }
    }

    @ViewBuilder
    private func issueSheet(_ target: MobileThreadAIssueTarget) -> some View {
        if let item = target.aggregated {
            NavigationStack {
                MobileIssueDetailScreen(store: store, item: item)
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { issueTarget = nil } } }
            }
        }
    }

    /// T3 swipeAccessibilityHint : sans balayage possible, « Opens the thread » ; sinon l'indice de l'action.
    private func rowHint(_ row: MobileListRowData) -> String {
        guard !selecting && store.isConnected else { return "Opens the thread" }
        switch row.shelf {
        case .settled: return "Opens the thread. Swipe left to un-settle."
        case .snoozed: return "Opens the thread. Swipe left to wake."
        default: return "Opens the thread. Swipe left for settle and snooze actions."
        }
    }

    @ToolbarContentBuilder private var listToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            MobileWorkspaceConnectionTitle(store: store, onPress: { showEnvironments = true }) { MobileBrandTitle() }
                .modifier(MobileScreensSidebarHeaderLabel(on: sidebar))
        }.withoutGlass()
        ToolbarItem(placement: .topBarTrailing) {
            MobileRecentSearchesMenu(history: searchHistory,
                                     onRecall: { q in searching = true; query = q },
                                     onClear: { query = "" })
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button { searching = true } label: { Image(systemName: "magnifyingglass").foregroundStyle(T3M.fg) }
                .accessibilityLabel(sidebar ? "Search threads" : "Search")
        }
    }

    private func bottomOverlay<V: View>(_ content: V, model: MobileChatsListModel) -> some View {
        content
            .overlay(alignment: .bottom) { bottomBar(model) }
            .task(id: settledExpanded) {
                if settledExpanded && store.settledThreads.isEmpty { await store.refreshSettledThreads() }
            }
    }

    @ViewBuilder private func bottomBar(_ model: MobileChatsListModel) -> some View {
        if selecting {
            selectionBar(model)
        } else if let undo {
            undoBar(undo)
        } else {
            MobileHostPressurePill(store: store, onOpenThread: onOpen)
                .padding(.bottom, 104)
        }
    }

    private func selectionBar(_ model: MobileChatsListModel) -> some View {
        let all: [MobileListRowData] = model.active + model.working + model.snoozed + model.settled
        let picked: [ThreadSummary] = all.filter { selection.contains($0.id) }.map(\.thread)
        let plan = MobileBulkPlan(picked)
        let allSelected: Bool = !model.allIds.isEmpty && selection.isSuperset(of: model.allIds)
        return MobileThreadSelectionBar(
            plan: plan, allSelected: allSelected,
            onAction: { bulk($0, plan: plan) },
            onSnooze: { preset in snooze(preset, ids: plan.snooze) },
            onCustomSnooze: { customSnooze = plan.snooze },
            onToggleAll: { selection = selection.isSuperset(of: model.allIds) ? [] : Set(model.allIds) },
            onCancel: { selecting = false; selection = [] })
        .padding(.bottom, 96)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func undoBar(_ undo: MobileUndoNotice) -> some View {
        MobileUndoNoticeView(notice: undo) { Task { await revert(undo) } }
            .padding(.bottom, 104)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .task(id: undo.id) {
                try? await Task.sleep(for: .seconds(5))
                if self.undo?.id == undo.id { withAnimation { self.undo = nil } }
            }
    }

    private var groupRenameShown: Binding<Bool> {
        Binding(get: { groupRename != nil }, set: { if !$0 { groupRename = nil } })
    }
    private var newGroupShown: Binding<Bool> {
        Binding(get: { newGroupFor != nil }, set: { if !$0 { newGroupFor = nil } })
    }
    private var ungroupingShown: Binding<Bool> {
        Binding(get: { ungrouping != nil }, set: { if !$0 { ungrouping = nil } })
    }
    private var renamingShown: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }
    private var deletingShown: Binding<Bool> {
        Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
    }
    private var snoozeChooserShown: Binding<Bool> {
        Binding(get: { snoozeChooser != nil }, set: { if !$0 { snoozeChooser = nil } })
    }

    private func groupAlerts<V: View>(_ content: V) -> some View {
        let ungroupTitle: String = ungrouping.map { "Ungroup \($0)?" } ?? ""
        return content
            .alert("Rename group", isPresented: groupRenameShown) {
                TextField("Group name", text: $groupRenameText)
                Button("Cancel", role: .cancel) { groupRename = nil }
                Button("Rename") { renameGroup() }
            }
            .alert("New group", isPresented: newGroupShown) {
                TextField("Group name", text: $newGroupText)
                Button("Cancel", role: .cancel) { newGroupFor = nil }
                Button("Create") { createGroup() }
            } message: { Text("Threads in a group list together, also across projects and machines.") }
            .alert(ungroupTitle, isPresented: ungroupingShown) {
                Button("Cancel", role: .cancel) { ungrouping = nil }
                Button("Ungroup threads", role: .destructive) { ungroupThreads() }
            } message: { Text("Threads stay in their current lists.") }
    }

    private func renameGroup() {
        let next = groupRenameText.trimmingCharacters(in: .whitespaces)
        if let old = groupRename, !next.isEmpty, next != "subagents" {
            let ids = (store.shell?.activeThreads ?? []).filter { MobileThreadGroups.name($0) == old }.map(\.id)
            Task { await MobileThreadGroups.setGroup(store, ids: ids, name: next) }
        }
        groupRename = nil
    }

    private func createGroup() {
        let typed = newGroupText.trimmingCharacters(in: .whitespaces)
        // T3 : taper le nom d'un groupe listé rejoint ce groupe.
        let name = MobileThreadGroups.names(store.shell).first { $0.lowercased() == typed.lowercased() } ?? typed
        if let t = newGroupFor, !name.isEmpty, name != "subagents", MobileThreadGroups.name(t) != name {
            Task { await MobileThreadGroups.setGroup(store, ids: [t.id], name: name) }
        }
        newGroupFor = nil
    }

    private func ungroupThreads() {
        if let g = ungrouping {
            let ids = (store.shell?.activeThreads ?? []).filter { MobileThreadGroups.name($0) == g }.map(\.id)
            Task { await MobileThreadGroups.setGroup(store, ids: ids, name: "") }
        }
        ungrouping = nil
    }

    private func threadDialogs<V: View>(_ content: V) -> some View {
        let deleteTitle: String = deleting.map { "Delete \($0.title)?" } ?? ""
        return content
            .alert("Rename thread", isPresented: renamingShown) {
                TextField("Thread title", text: $renameText)
                Button("Cancel", role: .cancel) { renaming = nil }
                Button("Rename") { renameThread() }
            }
            .confirmationDialog(deleteTitle, isPresented: deletingShown, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let t = deleting { Task { await store.deleteThread(t.id) } }
                    deleting = nil
                }
                Button("Cancel", role: .cancel) { deleting = nil }
            } message: {
                Text("This deletes the thread and its history.")
            }
            .sheet(item: $handoff) { t in MobileThreadHandoffSheet(store: store, thread: t) }
            .sheet(item: $moveWorkspace) { t in moveWorkspaceSheet(t) }
            .confirmationDialog("Snooze until", isPresented: snoozeChooserShown,
                                titleVisibility: .visible, presenting: snoozeChooser) { t in snoozeChoices(t) }
            .alert("Could not snooze thread", isPresented: $snoozeExpired) {
                Button("OK", role: .cancel) { }
            } message: {
                Text("That snooze time has passed. Choose another time.")
            }
            .sheet(isPresented: customSnoozeShown) { customSnoozeSheet }
    }

    private func renameThread() {
        if let t = renaming, !renameText.trimmingCharacters(in: .whitespaces).isEmpty {
            Task { await store.updateThread(threadId: t.id, title: renameText) }
        }
        renaming = nil
    }

    private func moveWorkspaceSheet(_ t: ThreadSummary) -> some View {
        let folder: String? = t.worktreePath ?? store.shell?.projects.first { $0.id == t.projectId }?.rootPath
        return MobileThreadWorkspaceSheet(store: store, thread: t, mode: .project, currentFolder: folder)
            .presentationDetents([.medium, .large])
    }

    @ViewBuilder private func snoozeChoices(_ t: ThreadSummary) -> some View {
        ForEach(MobileSnoozePreset.defaults()) { p in
            Button("\(p.label), \(p.whenLabel)") { snooze(p, ids: [t.id]) }
        }
        Button("Custom…") { customSnooze = [t.id] }
        Button("Cancel", role: .cancel) { }
    }

    private var customSnoozeSheet: some View {
        MobileCustomSnoozeSheet { until in
            if let ids = customSnooze { act(.snooze(until), ids: ids) }
            customSnooze = nil
        } onCancel: { customSnooze = nil }
        .presentationDetents([.medium])
    }

    // MARK: Filters (ThreadListFilters.tsx)

    private var filterChips: some View {
        let projectName = store.shell?.projects.first { $0.id == projectScope }?.name
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Menu {
                    Button { } label: { Label("All environments", systemImage: "checkmark") }
                    if let env = store.shell?.environment { Button(env.name) { } }
                } label: { chip("All environments", chevron: true) }
                .accessibilityLabel("Filter threads by environment")
                Menu {
                    Picker("Project", selection: $projectScope) {
                        Text("All projects").tag("all")
                        ForEach(MobileProjectOrder.byActivity(store.shell, settled: store.settledThreads)) { p in Text(p.name).tag(p.id) }
                    }
                    .pickerStyle(.inline)
                } label: { chip(projectName ?? "All projects", chevron: true) }
                .accessibilityLabel("Filter threads by project")
                if projectScope != "all" {
                    Button { projectScope = "all" } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 18)).foregroundStyle(T3M.muted)
                            .frame(width: 32, height: 32)
                    }
                    .accessibilityLabel("Reset thread filters")
                }
                Button {
                    withAnimation(.snappy(duration: 0.25)) { selecting.toggle(); selection = [] }
                } label: { chip("Select", icon: "checkmark.circle", selected: selecting) }
                .buttonStyle(.plain)
                .accessibilityLabel(selecting ? "Cancel selection" : "Select threads")
            }
            .padding(.horizontal, 20)
        }
        .padding(.top, 2)
        .padding(.bottom, 10)
        .listRowInsets(EdgeInsets())
        .listRowBackground(T3M.screen)
        .listRowSeparator(.hidden)
    }

    private func chip(_ title: String, icon: String? = nil, chevron: Bool = false, selected: Bool = false) -> some View {
        HStack(spacing: 6) {
            if let icon { Image(systemName: icon).font(.system(size: 14)) }
            Text(title).font(.system(size: 15)).lineLimit(1)
            if chevron { Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold)) }
        }
        .foregroundStyle(selected ? T3M.fg : T3M.muted)
        .padding(.horizontal, 11)
        .frame(height: 29)
        .background(selected ? T3M.primary.opacity(0.35) : T3.hex(0x1F1F1F), in: Capsule())
        .overlay(Capsule().stroke(T3.hex(0x2A2A2A), lineWidth: 1))
    }

    // MARK: Empty states (HomeScreen.tsx)

    @ViewBuilder
    private var emptyState: some View {
        if sidebar { sidebarEmptyState } else { listEmptyState }
    }

    /// [ios-screens] ThreadNavigationSidebar.tsx listEmpty (barre latérale iPad).
    private var sidebarEmptyState: some View {
        let kind: MobileScreensSidebarListEmpty.Kind
        if !query.trimmingCharacters(in: .whitespaces).isEmpty {
            switch messageSearch.phase {
            case .pending, .idle: kind = .searching
            case .failed: kind = .searchFailed
            case .done: kind = .noMatch
            }
        } else if projectScope != "all" {
            kind = .noThreadsIn(store.shell?.projects.first { $0.id == projectScope }?.name ?? projectScope)
        } else {
            kind = .noThreads
        }
        return MobileScreensSidebarListEmpty(state: kind)
    }

    @ViewBuilder
    private var listEmptyState: some View {
        VStack(spacing: 6) {
            if query.isEmpty && projectScope == "all" {
                Text("No threads yet").font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg)
                Text("Start a thread with New chat.").font(.system(size: 14)).foregroundStyle(T3M.muted)
            } else if !query.isEmpty {
                // T3 v2ListEmpty : recherche des messages en cours, échec, ou aucun résultat.
                MobileThreadSearchEmptyState(phase: messageSearch.phase, query: query.trimmingCharacters(in: .whitespaces))
                    .padding(.top, -80)
            } else {
                Text("No threads in this project").font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg)
                Button("Reset thread filters") { projectScope = "all" }.font(.system(size: 14))
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity).padding(.top, 80).padding(.horizontal, 40)
        .listRowBackground(Color.clear).listRowSeparator(.hidden)
    }

    // MARK: Rows

    /// Lignes actives avec les groupes T3 (en-tête repliable, lignes du groupe sous un rail).
    @ViewBuilder
    private func activeEntries(_ items: [MobileListRowData]) -> some View {
        ForEach(MobileThreadGroups.entries(items)) { entry in
            switch entry {
            case .row(let r): rows([r])
            case .group(let name, let members):
                let collapsed = groupFolds.collapsed.contains(name)
                MobileThreadGroupHeader(
                    name: name, count: members.count, collapsed: collapsed,
                    active: members.contains { $0.thread.runState.isWorking || $0.status != nil },
                    onToggle: { withAnimation(.snappy(duration: 0.2)) { groupFolds.toggle(name) } },
                    onRename: { groupRenameText = name; groupRename = name },
                    onUngroup: { ungrouping = name })
                .listRowInsets(EdgeInsets())
                .listRowBackground(T3M.screen)
                .listRowSeparator(.hidden)
                if !collapsed { rows(members, rail: true) }
            }
        }
    }

    private func rows(_ items: [MobileListRowData], rail: Bool = false) -> some View {
        ForEach(items) { row in
            Button {
                if selecting {
                    if selection.contains(row.id) { selection.remove(row.id) } else { selection.insert(row.id) }
                } else {
                    MobileThreadVisits.shared.markVisited(row.thread)
                    searchHistory.remember(query)
                    onOpen(row.thread.id)
                }
            } label: {
                MobileListRow(data: row, selecting: selecting, selected: selection.contains(row.id),
                              onOpenIssues: { openIssues(row) })
                    .equatable()
                    .padding(.leading, rail ? 14 : 0)
                    .overlay(alignment: .leading) { if rail { MobileThreadGroupRail(last: row.id == items.last?.id) } }
            }
            .buttonStyle(MobileRowPressStyle())
            .listRowInsets(EdgeInsets())
            .listRowBackground(T3M.screen)
            // Native UIKit separator (no SwiftUI overlay per row): 1 pt, inset 20 like T3's hairline.
            .listRowSeparator(row.shelf == .active ? .visible : .hidden, edges: .bottom)
            .listRowSeparator(.hidden, edges: .top)
            .listRowSeparatorTint(T3M.border)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 20 }
            .accessibilityLabel(row.accessibilityLabel)
            .accessibilityHint(rowHint(row))
            .accessibilityActions {
                if let issue = MobileThreadIssueLinks.label(row.issues) {
                    Button(issue) { openIssues(row) }
                }
                if row.status?.label == "Woke" {
                    Button("Dismiss Woke notification") { act(.wake, ids: [row.thread.id]) }
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) { if !selecting { swipe(row) } }
            .contextMenu { if !selecting { contextMenu(row) } }
        }
    }

    /// resolveThreadListV2SwipeActions: primary Settle / Un-settle / Wake, secondary Snooze.
    @ViewBuilder
    private func swipe(_ row: MobileListRowData) -> some View {
        let t = row.thread
        switch row.shelf {
        case .settled:
            Button { act(.unsettle, ids: [t.id]) } label: { Label("Un-settle", systemImage: "arrow.uturn.backward") }
                .tint(T3M.muted)
                .accessibilityLabel("Un-settle \(t.title)")
        case .snoozed:
            Button { act(.wake, ids: [t.id]) } label: { Label("Wake", systemImage: "alarm") }
                .tint(T3M.primary)
                .accessibilityLabel("Wake \(t.title) now")
        default:
            Button { act(.settle, ids: [t.id]) } label: { Label("Settle", systemImage: "checkmark.circle") }
                .tint(T3M.emerald.opacity(0.8))
                .accessibilityLabel("Settle \(t.title)")
            Button { snoozeChooser = t } label: { Label("Snooze", systemImage: "clock") }
                .tint(T3M.warning.opacity(0.85))
                .accessibilityLabel("Choose when to snooze \(t.title)")
        }
    }

    /// Long-press menu, order of the T3 build: Settle, Snooze, Pin, Select, Rename, More, Delete.
    @ViewBuilder
    private func contextMenu(_ row: MobileListRowData) -> some View {
        let t = row.thread
        switch row.shelf {
        case .settled:
            Button { act(.unsettle, ids: [t.id]) } label: { Label("Un-settle", systemImage: "arrow.uturn.backward") }
        case .snoozed:
            Button { act(.wake, ids: [t.id]) } label: { Label("Wake now", systemImage: "alarm") }
        default:
            if row.status?.label == "Woke" {
                Button { act(.wake, ids: [t.id]) } label: { Label("Dismiss Woke notification", systemImage: "alarm") }
            }
            Button { act(.settle, ids: [t.id]) } label: { Label("Settle", systemImage: "checkmark.circle") }
        }
        if row.shelf != .settled {
            Menu {
                ForEach(MobileSnoozePreset.defaults()) { p in
                    Button { snooze(p, ids: [t.id]) } label: { Text(p.label); Text(p.whenLabel) }
                }
                Button("Custom…") { customSnooze = [t.id] }
            } label: { Label("Snooze", systemImage: "clock") }
        }
        if t.pinned == true {
            Button { act(.unpin, ids: [t.id]) } label: { Label("Unpin", systemImage: "pin.slash") }
        } else {
            Button { act(.pin, ids: [t.id]) } label: { Label("Pin", systemImage: "pin") }
        }
        Button { selecting = true; selection = [t.id] } label: { Label("Select", systemImage: "checkmark.circle") }
        Button { renameText = t.title; renaming = t } label: { Label("Rename", systemImage: "square.and.pencil") }
        if row.shelf != .settled {
            MobileThreadGroupMenuItems(
                thread: t, groups: MobileThreadGroups.names(store.shell),
                onJoin: { g in Task { await MobileThreadGroups.setGroup(store, ids: [t.id], name: g) } },
                onNew: { newGroupText = ""; newGroupFor = t },
                onRemove: { Task { await MobileThreadGroups.setGroup(store, ids: [t.id], name: "") } })
        }
        Menu {
            Button { MobileThreadVisits.shared.markUnread(t.id) } label: { Label("Mark unread", systemImage: "envelope.badge") }
            // [threads-A] T3 organize-menu : Move to project…, Turn into project, Arrange threads…, Move up / down.
            let pinnedOrder: [String]? = row.shelf == .active && t.pinned == true
                ? MobileThreadArrange.pinned(store.shell, nowMs: Int64(Date().timeIntervalSince1970 * 1000)).map(\.id) : nil
            MobileThreadAOrganizeMenu(
                thread: t, canTurnIntoProject: MobileThreadAOrganizeMenu.canTurn(t, shell: store.shell),
                pinnedOrder: pinnedOrder, showsArrange: row.shelf != .snoozed,
                onMoveToProject: { moveWorkspace = t },
                onTurnIntoProject: { Task { turnFailure = await MobileThreadATurnIntoProject.run(store: store, threadId: t.id) } },
                onArrange: { arranging = true },
                onReorder: { order in Task { _ = await store.reorderThreads(section: "pinned", threadIds: order) } })
            // [threads-B1] T3 « New thread on branch » : brouillon du projet, la branche du fil est checkoutée d'abord.
            if let b = t.branch, !b.isEmpty {
                Button {
                    MobileThreadB1BranchCheckout.shared.pending = (t.projectId, b)
                    NotificationCenter.default.post(name: .mobilePRStartThread, object: nil, userInfo: ["projectId": t.projectId, "text": ""])
                } label: { Label("New thread on branch", systemImage: "arrow.triangle.branch") }
            }
            // T3 "continue-elsewhere" : feuille ThreadHandoff (MobileThreadHandoff.swift).
            Button { handoff = t } label: { Label("Continue on another machine", systemImage: "arrow.up.forward.app") }
            Button { UIPasteboard.general.string = t.title } label: { Label("Copy thread", systemImage: "text.bubble") }
            Button { UIPasteboard.general.string = t.id } label: { Label("Copy thread ID", systemImage: "doc.on.doc") }
            MobileThreadAAutoSettleMenu(thread: t) { never in Task { await store.setThreadAutoSettle(t.id, disabled: never) } }
        } label: { Label("More", systemImage: "ellipsis.circle") }
        Button(role: .destructive) { deleting = t } label: { Label("Delete", systemImage: "trash") }
    }

    private func shelf(_ label: String, count: Int, expanded: Binding<Bool>) -> some View {
        Button { withAnimation(.snappy(duration: 0.25)) { expanded.wrappedValue.toggle() } } label: {
            HStack(spacing: 8) {
                Text(label).font(.system(size: 13, weight: .medium)).frame(maxWidth: .infinity, alignment: .leading)
                Text("\(count)").font(.system(size: 13).monospacedDigit())
                Image(systemName: "chevron.down").font(.system(size: 12))
                    .rotationEffect(.degrees(expanded.wrappedValue ? 0 : -90))
            }
            .foregroundStyle(T3M.muted)
            .padding(.horizontal, 20)
            .frame(minHeight: 32)
            .padding(.top, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
        .listRowBackground(T3M.screen)
        .listRowSeparator(.hidden)
        .accessibilityLabel("\(count) \(label.lowercased()) thread\(count == 1 ? "" : "s")")
        .accessibilityHint(expanded.wrappedValue ? "Collapses the \(label.lowercased()) threads." : "Expands the \(label.lowercased()) threads.")
    }

    // MARK: Actions + undo (ThreadUndoNotice.tsx)

    enum Action { case settle, unsettle, snooze(Date), wake, pin, unpin }

    private func act(_ action: Action, ids: [String]) {
        guard !ids.isEmpty else { return }
        let threads = ids.compactMap { id in store.shell?.activeThreads.first { $0.id == id } ?? store.settledThreads.first { $0.id == id } }
        Task {
            for id in ids {
                switch action {
                case .settle: await store.settleThread(id)
                case .unsettle: await store.settleThread(id, settled: false)
                case .snooze(let d): await store.snoozeThread(id, until: d)
                case .wake: await store.snoozeThread(id, until: nil)
                case .pin: await store.updateThread(threadId: id, pinned: true)
                case .unpin: await store.updateThread(threadId: id, pinned: false)
                }
            }
            if case .settle = action { await store.refreshSettledThreads() }
        }
        selecting = false
        selection = []
        let kind: MobileUndoNotice.Kind?
        switch action {
        case .settle: kind = .settled
        case .snooze: kind = .snoozed
        case .unpin: kind = .unpinned
        default: kind = nil
        }
        if let kind {
            withAnimation(.snappy(duration: 0.25)) {
                undo = MobileUndoNotice(kind: kind, threads: threads.map { ($0.id, $0.snoozedUntilMs) })
            }
        }
    }

    /// resolveThreadListV2SnoozeMenuSelection: a preset whose time has passed while the menu was open is refused.
    private func snooze(_ preset: MobileSnoozePreset, ids: [String]) {
        guard preset.until > Date() else { snoozeExpired = true; return }
        act(.snooze(preset.until), ids: ids)
    }

    private func bulk(_ action: MobileBulkAction, plan: MobileBulkPlan) {
        switch action {
        case .settle: act(.settle, ids: plan.settle)
        case .unsettle: act(.unsettle, ids: plan.unsettle)
        case .wake: act(.wake, ids: plan.unsnooze)
        case .pin: act(.pin, ids: plan.pin)
        case .unpin: act(.unpin, ids: plan.unpin)
        case .markUnread:
            plan.markUnread.forEach { MobileThreadVisits.shared.markUnread($0) }
            selecting = false; selection = []
        case .delete:
            let ids = plan.delete
            selecting = false; selection = []
            Task { for id in ids { await store.deleteThread(id) } }
        }
    }

    private func revert(_ notice: MobileUndoNotice) async {
        withAnimation { undo = nil }
        for (id, previousSnooze) in notice.threads {
            switch notice.kind {
            case .settled: await store.settleThread(id, settled: false)
            case .snoozed:
                await store.snoozeThread(id, until: previousSnooze.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) })
            case .unpinned: await store.updateThread(threadId: id, pinned: true)
            }
        }
        await store.refreshSettledThreads()
    }
}

// MARK: - Row view (MOBILE_DEFAULT_STORED_LAYOUT: top = icon + title + time/status, bottom = error | PR + provider)

struct MobileListRow: View, Equatable {
    let data: MobileListRowData
    var selecting = false
    var selected = false
    /// [threads-A] Appui sur la pastille d'issue.
    var onOpenIssues: () -> Void = {}

    nonisolated static func == (a: MobileListRow, b: MobileListRow) -> Bool {
        a.data == b.data && a.selecting == b.selecting && a.selected == b.selected
    }

    var body: some View {
        let t = data.thread
        let compact = data.shelf == .settled || data.shelf == .snoozed
        HStack(alignment: .top, spacing: 12) {
            if selecting {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(selected ? T3M.primary : T3M.tertiary)
                    .frame(height: 24)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Group {
                        if let name = data.projectName { MobileScreensProjectIcon(projectId: t.projectId, name: name, size: 20) } else { NoProjectGlyph(size: 20) }
                    }
                    .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 5 }
                    Text(t.title)
                        .font(.system(size: 17))
                        .foregroundStyle(T3M.fg)
                        .lineLimit(selecting ? 2 : data.titleLines)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if t.pinned == true {
                        Image(systemName: "pin").font(.system(size: 11)).foregroundStyle(T3M.tertiary)
                    }
                    if t.runState.isWorking { MobileThreadHostPressureIcon(threadId: t.id) }
                    trailing
                }
                .frame(minHeight: 24)
                if !compact {
                    HStack(spacing: 8) {
                        if let error = data.error {
                            Text(error).font(.system(size: 13)).foregroundStyle(T3M.danger).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if !data.issues.isEmpty { MobileThreadAIssueChip(links: data.issues, onOpen: onOpenIssues) }
                        if let pr = data.pullRequest {
                            HStack(spacing: 4) {
                                MobileTabGlyph.pullRequest.resizable().scaledToFit().frame(width: 13, height: 13)
                                Text("\(pr)").font(.system(size: 14).monospacedDigit())
                            }
                            .foregroundStyle(data.pullRequestState == "merged" ? T3M.indigo : data.pullRequestState == "closed" ? T3M.danger : T3M.emerald)
                            .padding(.vertical, 6).padding(.horizontal, 4)
                            .contentShape(Rectangle())
                            // T3 useOpenThreadPullRequests : la pastille ouvre la PR (tap prioritaire sur la ligne).
                            .highPriorityGesture(TapGesture().onEnded {
                                NotificationCenter.default.post(name: .mobileOpenThreadPR, object: nil,
                                                                userInfo: ["number": pr, "projectId": t.projectId])
                            })
                            .padding(.vertical, -6).padding(.horizontal, -4)
                            .accessibilityLabel("Pull request \(pr)")
                        }
                        MobileProviderLogo(provider: t.providerInstanceId, size: 15).opacity(0.75)
                    }
                    .padding(.leading, 28)
                    .frame(minHeight: 17)
                }
            }
        }
        // FADED_CARD_STYLE: rows in the Working / Snoozed / Settled shelves are drawn at 55 %.
        .opacity(data.shelf == .active ? 1 : 0.55)
        .padding(.horizontal, 20)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: selecting ? nil : data.rowHeight, alignment: .top)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var trailing: some View {
        if data.shelf == .snoozed {
            HStack(spacing: 4) {
                Image(systemName: "alarm").font(.system(size: 13))
                Text(data.timeLabel).font(.system(size: 15))
            }
            .foregroundStyle(T3M.sky)
        } else if let s = data.status {
            HStack(spacing: 4) {
                Image(systemName: s.symbol).font(.system(size: 13, weight: .semibold))
                if let start = s.timerStartMs {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text("\(s.label) \(Self.workingDuration(Int64(ctx.date.timeIntervalSince1970 * 1000) - start))")
                            .font(.system(size: 15, weight: .bold).monospacedDigit())
                    }
                } else {
                    Text(s.label).font(.system(size: 15, weight: .bold))
                }
            }
            .foregroundStyle(s.color)
        } else {
            Text(data.timeLabel).font(.system(size: 15)).foregroundStyle(T3M.tertiary)
        }
    }

    /// formatWorkingDurationLabel: seconds under a minute, then minutes, then hours.
    static func workingDuration(_ ms: Int64) -> String {
        let s = max(0, ms / 1000)
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }
}

// MARK: - Undo notice

struct MobileUndoNotice: Identifiable {
    enum Kind { case settled, snoozed, unpinned }
    let id = UUID()
    let kind: Kind
    let threads: [(String, Int64?)]

    var text: String {
        let n = threads.count
        switch kind {
        case .settled: return n == 1 ? "Settled thread" : "Settled \(n) threads"
        case .snoozed: return n == 1 ? "Snoozed thread" : "Snoozed \(n) threads"
        case .unpinned: return n == 1 ? "Unpinned thread" : "Unpinned \(n) threads"
        }
    }
}

struct MobileUndoNoticeView: View {
    let notice: MobileUndoNotice
    let onUndo: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            Text(notice.text).font(.system(size: 15)).foregroundStyle(T3M.fg)
            Spacer(minLength: 8)
            Button("Undo", action: onUndo).font(.system(size: 15, weight: .semibold)).foregroundStyle(T3M.primary)
        }
        .padding(.horizontal, 18)
        .frame(height: 48)
        .background(.regularMaterial, in: Capsule())
        .padding(.horizontal, 20)
    }
}

// MARK: - Selection bar (ThreadListSelectionBar.tsx)

/// resolveBulkThreadActions (client-runtime threadSelection.ts), for the actions this server offers
/// (no archive, no title regeneration): which selected threads each action applies to.
struct MobileBulkPlan: Equatable {
    var count = 0
    var settle: [String] = []
    var unsettle: [String] = []
    var snooze: [String] = []
    var unsnooze: [String] = []
    var pin: [String] = []
    var unpin: [String] = []
    var markUnread: [String] = []
    var delete: [String] = []

    init() {}

    init(_ threads: [ThreadSummary], now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        count = threads.count
        for t in threads {
            if t.settledAtMs != nil { unsettle.append(t.id) } else { settle.append(t.id) }
            let snoozed = (t.snoozedUntilMs ?? 0) > now
            if snoozed { unsnooze.append(t.id) }
            if t.settledAtMs == nil { snooze.append(t.id) }
            if t.pinned == true { unpin.append(t.id) } else { pin.append(t.id) }
            if t.runState.kind == "completed" { markUnread.append(t.id) }
            delete.append(t.id)
        }
    }

    /// "settle" first, else "unsettle".
    var primaryIsUnsettle: Bool { settle.isEmpty && !unsettle.isEmpty }
    /// Wake replaces Snooze when every selected thread is snoozed.
    var secondaryIsWake: Bool { count > 0 && unsnooze.count == count }

    /// isSubset: "Settle (2)" only when the action covers part of the selection.
    func label(_ verb: String, _ n: Int) -> String { n > 0 && n < count ? "\(verb) (\(n))" : verb }
}

struct MobileThreadSelectionBar: View {
    let plan: MobileBulkPlan
    let allSelected: Bool
    let onAction: (MobileBulkAction) -> Void
    let onSnooze: (MobileSnoozePreset) -> Void
    let onCustomSnooze: () -> Void
    let onToggleAll: () -> Void
    let onCancel: () -> Void

    private var count: Int { plan.count }

    /// ThreadListSelectionBar.tsx: top row (cancel, "N selected", Select all), hairline, then
    /// Settle / Un-settle (primary pill), Snooze / Wake (secondary pill) and More actions.
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: onCancel) {
                    Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)).frame(width: 40, height: 40)
                }
                .foregroundStyle(T3M.fg)
                .accessibilityLabel("Cancel selection")
                Text(count == 0 ? "Select threads" : "\(count) selected")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.fg).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.updatesFrequently)
                Button(allSelected ? "Deselect all" : "Select all", action: onToggleAll)
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(T3M.primary)
                    .padding(.horizontal, 10).frame(minHeight: 40)
            }
            Rectangle().fill(T3M.border).frame(height: 1).padding(.top, 4).padding(.bottom, 10)
            HStack(spacing: 8) {
                let primaryIds = plan.primaryIsUnsettle ? plan.unsettle : plan.settle
                Button { onAction(plan.primaryIsUnsettle ? .unsettle : .settle) } label: {
                    Label(plan.primaryIsUnsettle ? plan.label("Un-settle", plan.unsettle.count) : plan.label("Settle", plan.settle.count),
                          systemImage: plan.primaryIsUnsettle ? "arrow.uturn.backward" : "checkmark")
                        .font(.system(size: 13, weight: .medium)).frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(primaryIds.isEmpty ? T3M.muted : Color.white)
                        .background(primaryIds.isEmpty ? T3M.border : T3M.primary, in: Capsule())
                }
                .disabled(primaryIds.isEmpty)
                if plan.secondaryIsWake {
                    Button { onAction(.wake) } label: {
                        pill(plan.label("Wake", plan.unsnooze.count), icon: "clock", enabled: true)
                    }
                } else {
                    Menu { snoozeMenu } label: {
                        pill(plan.label("Snooze", plan.snooze.count), icon: "clock", enabled: !plan.snooze.isEmpty)
                    }
                    .disabled(plan.snooze.isEmpty)
                    .accessibilityLabel(plan.label("Snooze", plan.snooze.count))
                }
                Menu { moreMenu } label: {
                    Image(systemName: "ellipsis").font(.system(size: 18, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .foregroundStyle(count == 0 ? T3M.muted : T3M.fg)
                        .background(Circle().fill(T3M.screen).overlay(Circle().stroke(T3M.border)))
                }
                .disabled(count == 0)
                .accessibilityLabel("More actions")
            }
        }
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
    }

    private func pill(_ title: String, icon: String, enabled: Bool) -> some View {
        Label(title, systemImage: icon)
            .font(.system(size: 13, weight: .medium)).frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(enabled ? T3M.fg : T3M.muted)
            .background(Capsule().fill(T3M.screen).overlay(Capsule().stroke(T3M.border)))
    }

    @ViewBuilder
    private var snoozeMenu: some View {
        ForEach(MobileSnoozePreset.defaults()) { p in
            Button { onSnooze(p) } label: { Text(p.label); Text(p.whenLabel) }
        }
        Button("Custom…", action: onCustomSnooze)
    }

    /// moreMenuActions, same order as T3.
    @ViewBuilder
    private var moreMenu: some View {
        if !plan.primaryIsUnsettle && !plan.unsettle.isEmpty {
            Button { onAction(.unsettle) } label: { Label(plan.label("Un-settle", plan.unsettle.count), systemImage: "arrow.uturn.backward") }
        }
        if !plan.secondaryIsWake && !plan.unsnooze.isEmpty {
            Button { onAction(.wake) } label: { Label(plan.label("Wake", plan.unsnooze.count), systemImage: "clock") }
        }
        if plan.secondaryIsWake && !plan.snooze.isEmpty {
            Menu { snoozeMenu } label: { Label(plan.label("Snooze", plan.snooze.count), systemImage: "clock") }
        }
        if !plan.pin.isEmpty {
            Button { onAction(.pin) } label: { Label(plan.label("Pin", plan.pin.count), systemImage: "pin") }
        }
        if !plan.unpin.isEmpty {
            Button { onAction(.unpin) } label: { Label(plan.label("Unpin", plan.unpin.count), systemImage: "pin.slash") }
        }
        if !plan.markUnread.isEmpty {
            Button { onAction(.markUnread) } label: { Label(plan.label("Mark unread", plan.markUnread.count), systemImage: "envelope.badge") }
        }
        if !plan.delete.isEmpty {
            Button(role: .destructive) { onAction(.delete) } label: { Label(plan.label("Delete", plan.delete.count), systemImage: "trash") }
        }
    }
}

enum MobileBulkAction { case settle, unsettle, wake, pin, unpin, markUnread, delete }

// MARK: - Custom snooze (CustomSnoozeSheet.tsx)

struct MobileCustomSnoozeSheet: View {
    let onSnooze: (Date) -> Void
    let onCancel: () -> Void
    @State private var mode = "date"
    @State private var date = Date().addingTimeInterval(MobileListsDebug.flag("FONDATION_SNOOZE_PAST") ? -3600 : 3600)
    @State private var amount = MobileListsDebug.flag("FONDATION_SNOOZE_PAST") ? 0 : 1
    @State private var unit = "hours"
    @State private var error: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Picker("Snooze mode", selection: $mode) {
                    Text("Date and time").tag("date")
                    Text("Duration").tag("duration")
                }
                .pickerStyle(.segmented)
                .onChange(of: mode) { error = nil }
                if mode == "date" {
                    DatePicker("Snooze until", selection: $date, in: (MobileListsDebug.flag("FONDATION_SNOOZE_PAST") ? Date.distantPast : Date())...,
                               displayedComponents: [.date, .hourAndMinute])
                        .datePickerStyle(.compact)
                } else {
                    HStack(spacing: 0) {
                        Picker("Duration amount", selection: $amount) {
                            ForEach((MobileListsDebug.flag("FONDATION_SNOOZE_PAST") ? 0 : 1)...99, id: \.self) { Text("\($0)").tag($0) }
                        }
                        .pickerStyle(.wheel).labelsHidden().frame(height: 180).clipped()
                        Picker("Duration unit", selection: $unit) {
                            Text("Minutes").tag("minutes")
                            Text("Hours").tag("hours")
                            Text("Days").tag("days")
                        }
                        .pickerStyle(.wheel).labelsHidden().frame(height: 180).clipped()
                    }
                }
                if let error { Text(error).font(.system(size: 13)).foregroundStyle(T3M.danger) }
                Spacer(minLength: 0)
            }
            .padding(16)
            .navigationTitle("Custom snooze")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { onCancel() } label: { Image(systemName: "xmark") }.accessibilityLabel("Cancel custom snooze")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Snooze") { confirm() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func confirm() {
        if mode == "date" {
            guard date > Date() else { error = "Choose a date and time in the future."; return }
            onSnooze(date)
        } else {
            guard amount > 0 else { error = "Enter a positive duration."; return }
            let mult: Double = unit == "minutes" ? 60 : unit == "hours" ? 3600 : 86_400
            onSnooze(Date().addingTimeInterval(Double(amount) * mult))
        }
    }
}

// MARK: - Add project (projects/AddProjectScreen.tsx, local folder path on the paired machine)

struct MobileAddProjectSheet: View {
    @Bindable var store: FondationStoreViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var path = ""
    @State private var name = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("/Users/me/code/project", text: $path)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("Project folder")
                    TextField("Name", text: $name)
                        .accessibilityLabel("Project name")
                } header: {
                    Text(store.shell.map { "Folder on \($0.environment.name)" } ?? "Folder")
                } footer: {
                    Text("The folder must already exist on that machine.")
                }
            }
            .navigationTitle("Add project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let root = path.trimmingCharacters(in: .whitespaces)
                        let title = name.isEmpty ? (root as NSString).lastPathComponent : name
                        Task { await store.createProject(name: title, rootPath: root); dismiss() }
                    }
                    .disabled(path.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Project monogram + colour (packages/shared projectMonogram.ts, lib/projectIcon.ts)

enum MobileProjectIcon {
    /// Tailwind 400 shades of ProjectIconColor.literals, in order (dark appearance).
    private static let palette: [UInt32] = [
        0x9CA3AF, 0xF87171, 0xFB923C, 0xFBBF24, 0xFACC15, 0xA3E635, 0x4ADE80, 0x34D399, 0x2DD4BF,
        0x22D3EE, 0x38BDF8, 0x60A5FA, 0x818CF8, 0xA78BFA, 0xC084FC, 0xE879F9, 0xF472B6, 0xFB7185,
    ]

    /// projectMonogramColor: index = (index * 31 + codePoint) % 18 over the NFKC, trimmed, lowercased name.
    /// Rows ask for the same few names on every scroll frame: hash and split each name once.
    nonisolated(unsafe) private static var colorCache: [String: Color] = [:]
    nonisolated(unsafe) private static var monogramCache: [String: String] = [:]

    static func color(for name: String) -> Color {
        if Thread.isMainThread, let c = colorCache[name] { return c }
        let c = computeColor(for: name)
        if Thread.isMainThread { colorCache[name] = c }
        return c
    }

    static func monogram(_ name: String) -> String {
        if Thread.isMainThread, let m = monogramCache[name] { return m }
        let m = computeMonogram(name)
        if Thread.isMainThread { monogramCache[name] = m }
        return m
    }

    private static func computeColor(for name: String) -> Color {
        let seed = name.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespaces).lowercased()
        var index: UInt64 = 0
        for scalar in (seed.isEmpty ? "project" : seed).unicodeScalars {
            index = (index * 31 + UInt64(scalar.value)) % UInt64(palette.count)
        }
        return T3.hex(palette[Int(index)])
    }

    /// projectMonogram: first letter of the first word, then its first digit, else the first letter of the
    /// last word, else the last letter of the only word ("onepass" -> "OS", "soma-health" -> "SH").
    private static func computeMonogram(_ name: String) -> String {
        let words = name.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
        guard let firstWord = words.first, let first = firstWord.first else { return "PR" }
        let second: Character
        if let digit = firstWord.dropFirst().first(where: \.isNumber) {
            second = digit
        } else if words.count > 1, let c = words.last?.first {
            second = c
        } else {
            second = firstWord.last ?? first
        }
        let a = String(String(first).uppercased().prefix(1))
        let b = String(String(second).uppercased().prefix(1))
        return a + b
    }
}
