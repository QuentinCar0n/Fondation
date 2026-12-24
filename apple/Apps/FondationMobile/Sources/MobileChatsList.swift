import SwiftUI
import UIKit
import FondationKit

// Chats tab, iOS parity (area ios-lists).
// Sources: features/home/HomeScreen.tsx, home/ThreadListFilters.tsx, home/ThreadUndoNotice.tsx,
// threads/thread-list-v2-items.tsx, threads/ThreadListSelectionBar.tsx, threads/CustomSnoozeSheet.tsx,
// client-runtime threadRowLayout.ts (MOBILE_DEFAULT_STORED_LAYOUT) and state/threadSettled.ts (snooze presets).

// MARK: - Read state ("Done" = unread finished turn DONE_STATUS_LABEL)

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
    /// "Mark unread": forget the visit so the next finished turn reads as new.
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

    static func of(_ t: ThreadSummary, unread: Bool, connection: MobileConnectionPhase = .connected,
                   goalActive: Bool = false, childWaits: Bool = false) -> MobileListStatus? {
        let k = t.runState.kind
        // [ios-parity2] Un fil au travail suit la connexion de son environnement.
        if t.runState.isWorking || k == "starting" {
            switch connection {
            case .connecting: return .init(label: "Connecting", symbol: "wifi.slash", color: MStyle.muted)
            case .reconnecting: return .init(label: "Reconnecting", symbol: "wifi.slash", color: MStyle.muted)
            case .unavailable: return .init(label: "Offline", symbol: "wifi.slash", color: MStyle.muted)
            case .connected: break
            }
        }
        // One "Needs you" (FStatus, CORE-2) for an approval or a question, its own or of a chat under it.
        if t.waitsOnAnswer || t.pendingRequestKind == "user_input" || childWaits {
            return .init(label: FStatus.needsYou.label, symbol: FStatus.needsYou.symbol, color: FStatus.needsYouColor)
        }
        if k == "starting" { return .init(label: "Setting up", symbol: "circle.dashed", color: MStyle.sky, timerStartMs: t.runState.startedAtMs) }
        if t.runState.isWorking {
            // « Goal » quand le fil travaille vers un objectif actif.
            return .init(label: goalActive ? "Goal" : "Working", symbol: "circle.dashed", color: MStyle.sky, timerStartMs: t.runState.startedAtMs)
        }
        if t.runState.isPausedLimit { return .init(label: "Limited", symbol: "exclamationmark.circle", color: MStyle.warning) }
        if k == "failed" || k == "error" { return .init(label: "Failed", symbol: "exclamationmark.circle", color: MStyle.danger) }
        // The turn ended before an answer to its request: said until the chat is opened.
        if unread && t.requestExpired == true { return .init(label: ApprovalWords.expired, symbol: "clock", color: MStyle.muted) }
        if unread && k == "completed" { return .init(label: "Done", symbol: "checkmark.circle", color: MStyle.emerald) }
        // "woke" : snooze échu, pas encore effacé (Dismiss Woke notification).
        if let until = t.snoozedUntilMs, until <= Int64(Date().timeIntervalSince1970 * 1000) {
            return .init(label: "Woke", symbol: "alarm", color: MStyle.sky)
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
    /// [threads-A] Issues liées : pastille « Open issue #7 ».
    var issues: [MobileThreadIssueLinks.Link] = []
    /// Settings > Thread rows items, filled by `MobileThreadRowLanes.fill`.
    var branch: String?
    var worktree = false
    var environment: String?
    var subagents = 0
    var lines = ThreadRowLines(top: [], below: [])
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
    /// Same growth as the `.scaled` fonts of the row, so a row is as tall as its text.
    private static var titleFont: UIFont { .systemFont(ofSize: ScaledSize.of(ReadingMetrics.mobileListTitle)) }
    private static var trailingFont: UIFont { .systemFont(ofSize: ScaledSize.of(15), weight: .bold) }
    private static var timeFont: UIFont { .systemFont(ofSize: ScaledSize.of(15)) }

    private static func width(_ text: String, _ font: UIFont) -> CGFloat {
        let key = "\(font.pointSize)|\(font.fontName)|\(text)"
        if let w = widthCache[key] { return w }
        if widthCache.count > 4000 { widthCache.removeAll() }
        let w = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        widthCache[key] = w
        return w
    }

    static func apply(_ data: inout MobileListRowData) {
        if MobileChatRowMetrics.large { data.titleLines = MobileChatRowMetrics.titleLimit(large: true, wraps: false); return } // self-sized (#21)
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        let t = data.thread
        // List width minus 20 pt padding each side, 20 pt badge and 8 pt spacing.
        var available = MobileChatsListWidth.shared.width - 40 - 28
        if data.shelf == .snoozed {
            available -= 8 + 17 + width(data.timeLabel, timeFont)
        } else if let s = data.status {
            // Working timers grow ("Working 59m"): reserve the widest form.
            let label = s.timerStartMs != nil ? "\(s.label) 59m" : s.label
            available -= 8 + 17 + width(label, trailingFont)
        } else {
            available -= 8 + width(data.timeLabel, timeFont)
        }
        if t.pinned == true { available -= 8 + 12 }
        if t.runState.isWorking { available -= 8 + 16 }
        // Réglages > Thread rows > Title : "One line" garde le titre sur une ligne.
        let oneLine = !MobileChatRowMetrics.wraps
        let lines = oneLine || width(t.title, titleFont) <= available ? 1 : 2
        data.titleLines = lines
        let compact = data.shelf == .settled || data.shelf == .snoozed
        let title: CGFloat = lines == 1 ? ScaledSize.of(24) : ceil(titleFont.lineHeight * 2)
        data.rowHeight = 18 + title + (compact ? 0 : 4 + ScaledSize.of(17))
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
         linkedPullRequests: [String: UInt64] = [:], scope: String, query: String, messageHits: Set<String> = [],
         connection: MobileConnectionPhase = .connected, goals: Set<String> = [], archived: Set<String> = [],
         botHomeThreadIds: Set<String> = [], workingSection: Bool = true, scopeProjects: Set<String>? = nil) {
        var prByNumber: [UInt64: PullRequestSummary] = [:]
        for pr in pullRequests { prByNumber[pr.number] = pr }
        guard let shell else { return }
        var names: [String: String] = [:]
        for p in shell.projects { names[p.id] = p.name }
        var prByBranch: [String: PullRequestSummary] = [:]
        for pr in pullRequests where prByBranch[pr.headRef] == nil { prByBranch[pr.headRef] = pr }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let visits = MobileThreadVisits.shared, asked = WaitingChats.above(shell.activeThreads)
        // [bots] Bots' home threads and their projects' threads live on the bot pages, not in the lists.
        func hidden(_ t: ThreadSummary) -> Bool {
            MobileBotsData.hidesThread(projectId: t.projectId, threadId: t.id, homeThreadIds: botHomeThreadIds) || MainChatCenter.shared.owns(t) // #28: its own row
        }
        func keep(_ t: ThreadSummary) -> Bool {
            // Project filter: the scoped project and the projects grouped with it (Project grouping).
            t.isSideChat != true && !t.isListedInItsChat(among: shell.activeThreads) && !hidden(t) && (scope == "all" || (scopeProjects?.contains(t.projectId) ?? (t.projectId == scope)))
                && (q.isEmpty || t.title.lowercased().contains(q) || (t.branch?.lowercased().contains(q) ?? false)
                    || messageHits.contains(t.id)) // [ios-screens] Fils dont un message correspond
        }
        func row(_ t: ThreadSummary, _ shelf: MobileListShelf) -> MobileListRowData {
            let failed = t.runState.kind == "failed" || t.runState.kind == "error" || t.runState.isPausedLimit
            let branchPR = t.branch.flatMap { b in b == "main" || b == "master" ? nil : prByBranch[b] }
            let linked = linkedPullRequests[t.id]
            let pr = branchPR ?? linked.flatMap { prByNumber[$0] }
            let time: String
            if shelf == .snoozed, let until = t.snoozedUntilMs {
                time = FStyle.relative(now - (until - now)) // time left before wake, same "2h" format
            } else {
                time = FStyle.relative(shelf == .settled ? (t.settledAtMs ?? t.updatedAtMs) : t.updatedAtMs)
            }
            var data = MobileListRowData(
                thread: t, projectName: names[t.projectId],
                status: shelf == .settled || shelf == .snoozed ? nil
                    : MobileListStatus.of(t, unread: visits.isUnread(t), connection: connection, goalActive: goals.contains(t.id), childWaits: asked.contains(t.id)),
                shelf: shelf,
                // Un corps JSON de fournisseur se résume à son message (même règle que la bannière du fil).
                error: MessageOutbox.shared.holdsUnsent(t.id) ? "Not sent" : failed ? (t.runState.message?.isEmpty == false ? t.runState.message.flatMap(HumanErrors.cause(from:)) : nil) : nil,
                pullRequest: pr?.number ?? linked, pullRequestState: pr?.state, timeLabel: time)
            MobileRowMetrics.apply(&data)
            data.issues = MobileThreadIssueLinks.shared.byThread[t.id] ?? []
            return data
        }
        let visible = shell.activeThreads.filter(keep)
        // [threads-A] Pinned dans l'ordre manuel (Arrange threads, pinOrderKey).
        // Same order as the Mac sidebar: manual ranks from the daemon (ThreadListOrder).
        for t in MobileThreadArrange.pinnedOrdered(visible.filter({ $0.pinned == true }))
            + MobileThreadArrange.activeOrdered(visible.filter({ $0.pinned != true })) {
            if (t.snoozedUntilMs ?? 0) > now {
                snoozed.append(row(t, .snoozed))
            } else if workingSection && t.runState.isWorking && t.pendingApprovals == 0 && !asked.contains(t.id) {
                working.append(row(t, .working))
            } else {
                active.append(row(t, .active))
            }
        }
        snoozed.sort { ($0.thread.snoozedUntilMs ?? 0) < ($1.thread.snoozedUntilMs ?? 0) }
        // [ios-parity2] Les fils archivés restent dans « Archived threads », hors de l'étagère Settled.
        settled = settledThreads.filter { keep($0) && !archived.contains($0.id) }.map { row($0, .settled) }
        let hiddenSettled = settledThreads.filter(hidden).count
        settledCount = q.isEmpty && scope == "all" ? max(Int(shell.settledCount) - hiddenSettled, settled.count) : settled.count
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
    /// [iPad] Fil ouvert dans le détail : sa ligne est surlignée. nil sur iPhone.
    var selectedThreadId: String? = nil
    /// [iPad] Projet choisi dans la barre latérale (filtre de la liste) et retour du filtre de la liste.
    var projectFilter: String? = nil
    var onProjectScope: ((String?) -> Void)? = nil
    /// iPhone: the list is a page pushed over the new chat (home redesign, 2026-12-19). Its header has
    /// Settings (the one door) and Notifications on the left, and an arrow back to the new chat.
    var onClose: () -> Void = {}
    var onSettings: () -> Void = {}
    @State private var query = ""
    @State private var searching = false
    @State private var projectScope = "all"
    /// "All environments" or the connected one (ThreadListFilters.tsx): every listed thread comes from it.
    @State private var environmentScope = ThreadEnvironmentScope.all
    /// Settings > General > Working section (only without grouping by project).
    @AppStorage(MobilePref.workingSection.key) private var workingSection = true
    @State private var selecting = false
    @State private var selection: Set<String> = []
    @UIModeSetting private var uiMode // [ui-mode]
    @State private var undo: MobileUndoNotice?
    @State private var renaming: ThreadSummary?
    @State private var renameText = ""
    @State private var customSnooze: [String]?
    private var customSnoozeShown: Binding<Bool> {
        Binding(get: { customSnooze != nil }, set: { if !$0 { customSnooze = nil } })
    }
    @State private var deleting: ThreadSummary?
    /// Threads the selection bar asked to delete, waiting for the confirmation.
    @State private var bulkDeleting: [String]?
    @State private var handoff: ThreadSummary?
    /// [ios-threads] "move-workspace" : « Move to project… », feuille ThreadWorkspace mode project.
    @State private var moveWorkspace: ThreadSummary?
    @State private var snoozeExpired = false
    /// Swipe "Snooze" opens the "Snooze until" preset menu instead of snoozing at once.
    @State private var snoozeChooser: ThreadSummary?
    /// Groupes (MobileThreadGroups.swift).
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
    @State private var showArchived = false
    /// [threads-A] Feuille « Arrange threads », dossiers de projet (Boring sidebar), issue ouverte.
    @State private var arranging = false
    @State private var issueTarget: MobileThreadAIssueTarget?
    @State private var turnFailure: String?
    @State private var folderState = MobileThreadAFolderState.shared
    @State private var pending = MobilePendingTasks.shared
    @State private var discarding: MobilePendingTask?
    @State private var issueLinks = MobileThreadIssueLinks.shared
    /// Group by project (design/chat-list): Pinned, Chats without a project, then folded projects. On by default.
    @AppStorage("fondation.mobile.boringSidebar") private var boringSidebar = true
    /// Settings > General > Project grouping, applied to the grouped list (MobileProjectGrouping.swift).
    private let projectGrouping = MobileProjectGroupingReader()
    @AppStorage("fondation.mobile.shelf.working") private var workingExpanded = false
    @AppStorage("fondation.mobile.shelf.snoozed") private var snoozedExpanded = false
    @AppStorage("fondation.mobile.shelf.settled.v2") private var settledExpanded = true
    @State private var settledShown = W4SettledShowMore.initial // [w4]
    @State private var searchTaps = 0 // [motion] rebond de la loupe

    var body: some View {
        let model = MobileChatsListModel(shell: store.shell, settled: store.settledThreads, pullRequests: store.pullRequests,
                                         linkedPullRequests: links.pullRequestByThread, scope: projectScope, query: query,
                                         messageHits: query.isEmpty ? [] : messageSearch.threadIds,
                                         connection: MobileConnectionPhase.of(store), goals: MobileThreadGoalIndex.shared.active,
                                         archived: store.archivedThreadIds,
                                         botHomeThreadIds: MobileBotsData.homeThreadIds(store),
                                         workingSection: workingSection || boringSidebar,
                                         scopeProjects: projectScope == "all" ? nil : projectGrouping.groups(store.shell).scope(projectScope))
        // Chaîne découpée en étapes : chaque fonction est vérifiée séparément (temps de type-check Xcode 26).
        return threadDialogs(groupAlerts(bottomOverlay(chrome(list(model)), model: model)))
            .background(MStyle.screen.ignoresSafeArea())
    }

    private func list(_ model: MobileChatsListModel) -> some View {
        List { listContent(model) }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { MobileChatsListWidth.shared.width = $0 }
            // On the list, not on the chip: the header menu opens it too, chips scrolled away or not.
            .sheet(isPresented: $showArchived) {
                NavigationStack {
                    MobileArchivedThreadsScreen(store: store)
                        .navigationTitle("Archived chats")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showArchived = false } } }
                }
            }
            // [motion] Insertions et retraits de fils animés (ressort court).
            // Every shelf: a thread that settles or snoozes slides from one to the other.
            .animation(MobileMotion.snappy, value: model.active.map(\.id) + model.snoozed.map(\.id) + model.settled.map(\.id))
            // First load: the placeholder gives way to the list with the shared quick swap. A list
            // restored from the cache is there on the first frame and never animates.
            .animation(.mobileContentSwap, value: store.shell == nil)
    }

    @ViewBuilder private func listContent(_ model: MobileChatsListModel) -> some View {
        if sidebar && store.shell == nil { // [ios-screens] ThreadNavigationSidebar listEmpty
            MobileScreensSidebarListEmpty(state: store.hasAttemptedConnection && !store.isConnected ? .noEnvironment : .loading,
                                          onAddEnvironment: { addEnvironment = true })
        } else if store.shell == nil && store.hasAttemptedConnection && !store.isConnected {
            // Health works without the Mac: the destinations stay on top (iPhone).
            if !sidebar {
                MobileChatsDestinations(store: store, onArchived: { showArchived = true })
            }
            unavailableState
        } else if store.shell == nil {
            loadingState
        } else {
            if !selecting { MobileMainChatRow(store: store, query: query, messageHits: query.isEmpty ? [] : messageSearch.threadIds, selectedThreadId: selectedThreadId, onOpen: onOpen) } // #28
            if !sidebar && query.isEmpty && !selecting { // iPhone: the destinations of the old More menu
                MobileChatsDestinations(store: store, onArchived: { showArchived = true })
            }
            filterChips
            if environmentShown { threadEntries(model) } else { environmentEmptyState }
        }
    }

    /// Everything under the filter chips: pending tasks, bots, the shelves and their empty state.
    @ViewBuilder private func threadEntries(_ model: MobileChatsListModel) -> some View {
        // iPhone: the extensions' screens are among the destinations (MobileChatsDestinations).
        if sidebar && query.isEmpty && projectScope == "all" && !selecting { MobileExtensionSurfaceRows() }
        pendingRows
        // [bots] Bots above the projects: one row on iPhone, a section on the iPad sidebar.
        if query.isEmpty && projectScope == "all" && uiMode == .advanced { MobileAutomationsEntry(store: store, sidebar: sidebar) } // [ui-mode]
        // iPhone: the Bots row and its strip head the page (MobileChatsDestinations); the iPad sidebar keeps its section.
        if sidebar && query.isEmpty && projectScope == "all" {
            MobileBotsEntry(store: store, sidebar: sidebar)
        }
        if boringSidebar {
            organizedEntries(MobileChatsSections(model, shell: store.shell, settled: store.settledThreads,
                                                 scope: projectScope, query: query, groups: projectGrouping.groups(store.shell)))
        } else {
            activeEntries(model.active)
        }
        // Grouped by project, working threads stay in their chat or project (spinner glyph).
        if !boringSidebar && !model.working.isEmpty {
            shelf("Working", count: model.working.count, expanded: $workingExpanded)
            if workingExpanded { rows(model.working) }
        }
        if !model.snoozed.isEmpty {
            shelf("Snoozed", count: model.snoozed.count, expanded: $snoozedExpanded)
            if snoozedExpanded { shelfRows(model.snoozed) }
        }
        if model.settledCount > 0 {
            shelf("Settled", count: model.settledCount, expanded: $settledExpanded)
            if settledExpanded {
                // [w4] 10 fils réglés d'abord, puis par pages de 25.
                shelfRows(Array(model.settled.prefix(settledShown)))
                let hidden = model.settled.count - settledShown
                if hidden > 0 { W4SettledShowMore(hidden: hidden) { settledShown += W4SettledShowMore.page } }
            }
        }
        // La recherche retrouve aussi les fils archivés, avec le badge « Archived ».
        let archivedHits = archivedMatches
        if !archivedHits.isEmpty {
            Text("Archived").modifier(MobileSectionTitleStyle())
                .padding(.horizontal, 20).padding(.top, 8)
                .listRowInsets(EdgeInsets()).listRowBackground(MStyle.screen).listRowSeparator(.hidden)
            ForEach(archivedHits) { t in archivedHitRow(t) }
        }
        if model.active.isEmpty && model.working.isEmpty && model.snoozed.isEmpty && model.settledCount == 0 && archivedHits.isEmpty {
            emptyState
        }
        // iPhone: Archived chats is a destination row at the top of the page (the iPad sidebar keeps its chip).
    }

    private var archivedMatches: [ThreadSummary] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        // [bots] An archived bot thread (a deleted bot's home thread) stays out of search.
        return store.archivedThreads.filter {
            !isBotProject($0.projectId) && ($0.title.localizedCaseInsensitiveContains(q) || messageSearch.threadIds.contains($0.id))
        }
    }

    private func archivedHitRow(_ t: ThreadSummary) -> some View {
        Button { onOpen(t.id) } label: {
            HStack(spacing: 10) {
                Image(systemName: "archivebox").glyphFont(14).foregroundStyle(MStyle.muted)
                Text(t.title).textFont(ReadingMetrics.mobileListTitle).foregroundStyle(MStyle.fg).multilineTextAlignment(.leading).textLines(1, large: 6)
                Spacer(minLength: 6)
                Text("Archived").textFont(12, weight: .medium).foregroundStyle(MStyle.muted)
                    .padding(.horizontal, 7).frame(minHeight: 20)
                    .background(MStyle.chip, in: Capsule())
            }
            .padding(.horizontal, 20).textRow(height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets()).listRowBackground(MStyle.screen).listRowSeparator(.hidden)
        .swipeActions(edge: .trailing) {
            Button { Task { _ = await store.archiveThreads([t.id], archived: false) } } label: { Label("Unarchive", systemImage: "arrow.uturn.backward") }
                .tint(MobileSwipeTint.archive)
        }
        .accessibilityLabel("\(t.title), Archived")
    }

    /// The Mac cannot be reached and nothing is cached: the app's one failure state
    /// (MobileConnectionStatus.swift), "Pair a Mac" when none is paired.
    private var unavailableState: some View {
        MobileFailureState(store: store) { store.retryConnectionNow() }
            .padding(.top, sidebar ? 120 : 24)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear).listRowSeparator(.hidden)
    }

    private var loadingState: some View {
        VStack(spacing: 8) {
            Text("Loading environments").textFont(18, weight: .bold).foregroundStyle(MStyle.fg)
            Text("Checking saved environments on this device.").textFont(14).foregroundStyle(MStyle.muted)
                .multilineTextAlignment(.center)
            ProgressView().padding(.top, 20)
        }
        .padding(.horizontal, 50)
        .frame(maxWidth: .infinity).padding(.top, 230)
        .listRowBackground(Color.clear).listRowSeparator(.hidden)
    }

    // One modifier chain per concern: as a single chain, `chrome` took the type checker past its
    // limit on the CI runners ("unable to type-check this expression in reasonable time").
    private func chrome<V: View>(_ content: V) -> some View {
        chromeScope(chromeAlerts(chromeTasks(chromeSearch(content))))
    }

    private func chromeSearch<V: View>(_ content: V) -> some View {
        content
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(MStyle.screen.ignoresSafeArea())
            .environment(\.defaultMinListRowHeight, 1)
            .environment(\.mobileDefaultProviders, store.defaultProvidersByProject)
            .modifier(MobileChatsSearch(phone: !sidebar, query: $query, searching: $searching, prompt: sidebar ? "Search" : "Search chats"))
            .sheet(isPresented: $addEnvironment) { MobileAddEnvironmentSheet(store: store) }
            .sheet(isPresented: $showEnvironments) { environmentsSheet }
            .onSubmit(of: .search) { searchHistory.remember(query) }
            // La requête est retenue au moment où la recherche se ferme (Close vide le champ).
            .onChange(of: query) { old, new in queryChanged(old: old, new: new) }
            .onChange(of: searching) { _, on in if !on { searchHistory.remember(query) } }
    }

    private func chromeTasks<V: View>(_ content: V) -> some View {
        content
            .task(id: query) { await messageSearch.run(query, base: store.baseURL) }
            .refreshable { await refreshAll() }
            .task(id: store.shell?.activeThreads.count) {
                await links.refresh(baseURL: store.baseURL)
                await issueLinks.refresh(baseURL: store.baseURL) // [threads-A]
            }
            .task(id: store.shell?.projects.map(\.id)) { await MobileProjectRepositories.shared.refresh(store) } // Project grouping
            .task(id: "\(store.isConnected)|\(store.isRealtimeStreaming)") { await pending.keepFlushing(store: store) } // [threads-A] boîte d'envoi (D10: also on stream recovery, then while a task waits)
    }

    private var discardingShown: Binding<Bool> {
        Binding(get: { discarding != nil }, set: { if !$0 { discarding = nil } })
    }

    private var turnFailureShown: Binding<Bool> {
        Binding(get: { turnFailure != nil }, set: { if !$0 { turnFailure = nil } })
    }

    private func chromeAlerts<V: View>(_ content: V) -> some View {
        let draft: Bool = discarding?.kind == .draft
        return content
            .alert(draft ? "Discard draft?" : "Delete pending chat?", isPresented: discardingShown) {
                Button("Cancel", role: .cancel) { discarding = nil }
                Button(draft ? "Discard" : "Delete", role: .destructive) {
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
            .alert("Could not turn chat into project", isPresented: turnFailureShown) {
                Button("OK", role: .cancel) {}
            } message: { Text(turnFailure ?? "") }
    }

    private func chromeScope<V: View>(_ content: V) -> some View {
        let page = content // two statements: one chain is past Swift 6.2's type-check limit
            .onAppear {
                #if DEBUG
                if UserDefaults.standard.string(forKey: "FONDATION_OPEN_ARRANGE") == "1" { arranging = true }
                // Captures: -FONDATION_OPEN_HEALTH 1 pushes Health once, like the heart button.
                if UserDefaults.standard.string(forKey: "FONDATION_OPEN_HEALTH") == "1" && !MobileHealthButton.debugOpened {
                    MobileHealthButton.debugOpened = true
                    MobileScreens.push(.health)
                }
                #endif
            }
            .navigationBarTitleDisplayMode(.inline)
            .mobileTransparentHeader()
            // Scrolling the list or tapping it puts the search keyboard away (issue #24).
            .scrollDismissesKeyboard(.interactively).mobileKeyboardDismissOnPage()
            .toolbar { listToolbar }
            // The pencil returns to the draft; keep the native edge swipe for Back.
            .navigationBarBackButtonHidden(!sidebar)
            // iPhone: the tab bar is the Chats tab's (MobileNativeRoot.showsTabBarInChats); the pager
            // keeps this page alive under the new chat and its chats, so it never asks for the bar itself.
            .modifier(MobileChatsPageHost(enabled: !sidebar, store: store))
        return page
            // Bouton "New chat" (+) : le brouillon part sur le projet filtré (MobileNewChat).
            .onChange(of: projectScope, initial: true) { _, scope in
                MobileNewChat.filterProjectId = scope == "all" || scope == Project.noProjectId ? nil : scope
            }
            .onChange(of: projectScope) { _, scope in onProjectScope?(scope == "all" ? nil : scope) }
            .onChange(of: projectFilter, initial: true) { old, f in if f != nil || old != nil { projectScope = f ?? "all" } }
    }

    private var environmentsSheet: some View {
        NavigationStack {
            MobileEnvironmentsScreen(store: store)
                .navigationTitle("Computers").navigationBarTitleDisplayMode(.inline)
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
                .listRowInsets(EdgeInsets()).listRowBackground(MStyle.screen).listRowSeparator(.hidden)
            ForEach(tasks) { task in
                let name = store.shell?.projects.first { $0.id == task.projectId }?.name
                let verb = task.kind == .draft ? "Discard" : "Delete"
                Button {
                    // Le brouillon (ou la tâche) s'ouvre dans le composer de nouveau fil.
                    if task.kind == .queued { pending.remove(task.key); pending.saveDraft(projectId: task.projectId, text: task.text) }
                    NotificationCenter.default.post(name: .mobileScreensProjectAdded, object: task.projectId)
                } label: { MobilePendingTaskRow(task: task, projectName: name) }
                .buttonStyle(MobileRowPressStyle())
                .listRowInsets(EdgeInsets()).listRowBackground(MStyle.screen)
                .listRowSeparator(.visible, edges: .bottom).listRowSeparatorTint(MStyle.border)
                .accessibilityLabel(task.title)
                .accessibilityHint(task.kind == .draft ? "Opens the draft. Swipe left to discard."
                                   : "Sends when the environment reconnects. Opens the chat for editing. Swipe left to delete.")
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

    /// Organised list (MobileChatsOrganized.swift): Pinned, Chats, then Projects with 3 latest chats inline.
    @ViewBuilder
    private func organizedEntries(_ sections: MobileChatsSections) -> some View {
        if let flat = sections.flat {
            rows(flat, style: .flat)
        } else if let scoped = sections.scoped {
            // Project filter = the project's screen: its row (not foldable), then every chat.
            MobileProjectGroupRow(section: scoped, collapsed: false, onNewChat: { newChat(in: scoped.project.id) })
                .modifier(MobileChatsListChrome())
            rows(scoped.rows, style: .project)
        } else {
            if !sections.pinned.isEmpty {
                MobileChatsSectionHeader(title: "Pinned").modifier(MobileChatsListChrome())
                rows(sections.pinned, style: .flat)
            }
            // iPhone page: Projects first, then Recent (home redesign, 2026-12-19); the iPad sidebar keeps Chats first.
            if sidebar { chatsSection(sections) }
            projectsSection(sections)
            if !sidebar { chatsSection(sections) }
        }
    }

    @ViewBuilder
    private func chatsSection(_ sections: MobileChatsSections) -> some View {
            if !sections.chats.isEmpty {
                let key = MobileChatsSections.chatsKey
                let collapsed = folderState.collapsed.contains(key)
                let showAll = folderState.showAll.contains(key)
                let preview = MobileChatsSections.chatsPreview
                MobileChatsSectionHeader(title: sidebar ? "Chats" : "Recent", collapsed: collapsed, // iPhone: the page is already "Chats"
                                         onToggle: { withAnimation(MobileMotion.snappy) { folderState.toggle(key) } },
                                         onNew: { newChat(in: Project.noProjectId) },
                                         trailing: sidebar ? nil : AnyView(MobileChatsRecentMenu(
                                             selecting: selecting, history: searchHistory, advanced: uiMode == .advanced,
                                             onToggleSelect: { withAnimation(MobileMotion.snappy) { selecting.toggle(); selection = [] } },
                                             onRecall: { q in searching = true; query = q }, onClear: { query = "" })))
                    .modifier(MobileChatsListChrome())
                if !collapsed {
                    rows(showAll ? sections.chats : Array(sections.chats.prefix(preview)), style: .chats)
                    if sections.chats.count > preview {
                        MobileChatsShowAllRow(label: showAll ? "Show less" : "Show all \(sections.chats.count)", indent: 20) {
                            withAnimation(MobileMotion.snappy) { folderState.toggleShowAll(key) }
                        }
                        .modifier(MobileChatsListChrome())
                    }
                }
            }
    }

    @ViewBuilder
    private func projectsSection(_ sections: MobileChatsSections) -> some View {
            if !sections.projects.isEmpty {
                let projectsCollapsed = !sidebar && folderState.collapsed.contains(Self.projectsKey)
                MobileChatsSectionHeader(title: "Projects", count: sections.projects.count,
                                         collapsed: sidebar ? nil : projectsCollapsed,
                                         onToggle: sidebar ? nil : { withAnimation(MobileMotion.snappy) { folderState.toggle(Self.projectsKey) } })
                    .modifier(MobileChatsListChrome())
                if !projectsCollapsed { ForEach(sections.projects) { section in
                    let collapsed = folderState.collapsed.contains(section.id)
                    let preview = MobileChatsSections.projectPreview
                    MobileProjectGroupRow(section: section, collapsed: collapsed,
                                          onToggle: { withAnimation(MobileMotion.snappy) { folderState.toggle(section.id) } },
                                          onNewChat: { newChat(in: section.project.id) },
                                          onOpen: { openProject(section.project.id) })
                        .modifier(MobileChatsListChrome())
                    if !collapsed {
                        rows(Array(section.rows.prefix(preview)), style: .project)
                        if section.rows.count > preview {
                            MobileChatsShowAllRow(label: "Show all \(section.rows.count)", indent: 56) { openProject(section.project.id) }
                                .modifier(MobileChatsListChrome())
                        }
                    }
                } }
            }
    }

    /// Fold key of the iPhone "Projects" section.
    private static let projectsKey = "section.projects"

    /// Snoozed and Settled shelves: compact rows when grouped by project.
    @ViewBuilder
    private func shelfRows(_ items: [MobileListRowData]) -> some View {
        if boringSidebar { rows(items.map { MobileChatRowMetrics.sized($0, .flat) }, style: .flat) } else { rows(items) }
    }

    /// A draft in this project (same route as "project added").
    private func newChat(in projectId: String) {
        NotificationCenter.default.post(name: .mobileScreensProjectAdded, object: projectId)
    }

    /// "Show all" opens the project's list through the project filter chip (reset with its x).
    private func openProject(_ id: String) {
        withAnimation(MobileMotion.snappy) { projectScope = id }
    }

    private func openIssues(_ row: MobileListRowData) {
        // Une issue ouvre son écran, plusieurs ouvrent le fil.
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

    /// Sans balayage possible, « Opens the thread » ; sinon l'indice de l'action.
    private func rowHint(_ row: MobileListRowData) -> String {
        // selectionHint en mode sélection.
        if selecting { return selection.contains(row.id) ? "Deselects this chat." : "Selects this chat." }
        guard store.isConnected else { return "Opens the chat" }
        let snooze = MobileBulkPlan.canSnooze(row.thread)
        switch row.shelf {
        case .settled: return snooze ? "Opens the chat. Swipe right to un-settle, left to archive or snooze." : "Opens the chat. Swipe right to un-settle, left to archive or delete."
        case .snoozed: return snooze ? "Opens the chat. Swipe right to wake, left to snooze." : "Opens the chat. Swipe right to wake, left to delete."
        default: return "Opens the chat. Swipe right for \(W4ThreadSwipe.full.label.lowercased()), left for more actions."
        }
    }

    @ToolbarContentBuilder private var listToolbar: some ToolbarContent {
        if sidebar {
            sidebarToolbar
        } else {
            // iPhone page (home redesign, 2026-12-19): Settings, Notifications, the account, back to the new chat.
            MobileChatsPageToolbar(onSettings: onSettings, onClose: onClose)
        }
    }

    /// iPad sidebar header: brand, recent searches, Health, search, bell, Mac screen, usage, New chat.
    @ToolbarContentBuilder private var sidebarToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            MobileWorkspaceConnectionTitle(store: store, onPress: { showEnvironments = true }) {
                MobileBrandTitle().modifier(MobileScreensSidebarHeaderLabel(on: true)) } // the pill speaks for itself (#8)
        }.withoutGlass()
        if uiMode == .advanced {
            // [ui-mode] Recent searches: advanced only (the search field keeps its own history).
            ToolbarItem(placement: .topBarTrailing) {
                MobileRecentSearchesMenu(history: searchHistory,
                                         onRecall: { q in searching = true; query = q },
                                         onClear: { query = "" })
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            MobileHealthButton { MobileScreens.push(.health) }
        }
        ToolbarItem(placement: .topBarTrailing) {
            // Usage ring (MobileUsageRing.swift) in the same item as Search: a fourth trailing item would
            // push the header buttons into the overflow menu.
            HStack(spacing: 14) {
                Button { searchTaps += 1; searching = true } label: {
                    Image(systemName: "magnifyingglass").foregroundStyle(MStyle.fg).symbolEffect(.bounce, value: searchTaps) // [motion]
                }
                    .accessibilityLabel("Search chats")
                    .accessibilityIdentifier("fd.sidebar.search") // E2E contract: the .searchable field has no settable id
                // [notices] The bell: what waits for an answer, in the same item (no overflow).
                NoticeInboxButton(size: 16)
                // Bureau à distance du Mac (MobileRemoteDesktop.swift) : seulement quand il est activé.
                MobileRemoteDesktopButton(store: store)
                MobileUsageRingButton(store: store)
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            // iPad : le brouillon New chat s'ouvre dans la colonne de détail (même écran que l'accueil).
            Button(action: onCompose) { Image(systemName: "plus").foregroundStyle(MStyle.fg) }
                .accessibilityLabel("New chat")
                .accessibilityIdentifier("fd.sidebar.newThread") // E2E contract
        }
    }

    private func bottomOverlay<V: View>(_ content: V, model: MobileChatsListModel) -> some View {
        content
            .overlay(alignment: .bottom) { bottomBar(model) }
            // [notices] Host pressure feeds NoticeCenter; its banner (NoticeSurfaceHost) is the only one.
            .background { MobileHostPressureWatch(store: store) }
            .task(id: settledExpanded) {
                if settledExpanded && store.settledThreads.isEmpty { await store.refreshSettledThreads() }
                await store.refreshArchivedThreads()
                // The bots strip loads them itself, but it only shows once a bot exists (iPhone).
                if !sidebar && store.bots.isEmpty { await store.refreshBots() }
            }
            .task(id: store.shell?.activeThreads.filter { $0.runState.isWorking }.map(\.id)) {
                await MobileThreadGoalIndex.shared.refresh(store.baseURL)
            }
    }

    @ViewBuilder private func bottomBar(_ model: MobileChatsListModel) -> some View {
        if selecting {
            selectionBar(model)
        } else if let undo {
            undoBar(undo)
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
                try? await Task.sleep(for: .seconds(8)) // time to read the bar and reach Undo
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
    private var bulkDeletingShown: Binding<Bool> {
        Binding(get: { bulkDeleting != nil }, set: { if !$0 { bulkDeleting = nil } })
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
            } message: { Text("Chats in a group list together, also across projects and machines.") }
            .alert(ungroupTitle, isPresented: ungroupingShown) {
                Button("Cancel", role: .cancel) { ungrouping = nil }
                Button("Ungroup chats", role: .destructive) { ungroupThreads() }
            } message: { Text("Chats stay in their current lists.") }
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
        // Taper le nom d'un groupe listé rejoint ce groupe.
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
            .alert("Rename chat", isPresented: renamingShown) {
                TextField("Chat title", text: $renameText)
                Button("Cancel", role: .cancel) { renaming = nil }
                Button("Rename") { renameThread() }
            }
            .confirmationDialog(deleteTitle, isPresented: deletingShown, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let t = deleting { delete([t.id]) }
                    deleting = nil
                }
                Button("Cancel", role: .cancel) { deleting = nil }
            } message: {
                Text("This deletes the chat and its history.")
            }
            .confirmationDialog(bulkDeleting.map { $0.count == 1 ? "Delete this chat?" : "Delete \($0.count) chats?" } ?? "",
                                isPresented: bulkDeletingShown, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let ids = bulkDeleting { delete(ids) }
                    bulkDeleting = nil
                }
                Button("Cancel", role: .cancel) { bulkDeleting = nil }
            } message: {
                Text("This deletes the chats and their history. It can't be undone. Archive them to keep them out of the way instead.")
            }
            .sheet(item: $handoff) { t in MobileThreadHandoffSheet(store: store, thread: t) }
            .sheet(item: $moveWorkspace) { t in moveWorkspaceSheet(t) }
            .confirmationDialog("Snooze until", isPresented: snoozeChooserShown,
                                titleVisibility: .visible, presenting: snoozeChooser) { t in snoozeChoices(t) }
            .alert("Could not snooze chat", isPresented: $snoozeExpired) {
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

    /// The connected environment: the daemon that lists these threads.
    private var environmentOptions: [ThreadEnvironmentScope.Option] {
        store.shell.map { [ThreadEnvironmentScope.Option(id: $0.environment.environmentId, name: $0.environment.name)] } ?? []
    }

    /// A choice that no longer matches (environment switched) counts as all environments.
    private var currentEnvironmentScope: ThreadEnvironmentScope { environmentScope.validated(environmentOptions) }

    private var environmentShown: Bool { currentEnvironmentScope.includes(store.shell?.environment.environmentId) }

    private var environmentChoice: Binding<String?> {
        Binding(get: { currentEnvironmentScope.environmentId }, set: { environmentScope = ThreadEnvironmentScope(environmentId: $0) })
    }

    private func resetThreadFilters() {
        projectScope = "all"
        environmentScope = .all
    }

    /// No thread of the chosen environment in this list.
    private var environmentEmptyState: some View {
        VStack(spacing: 6) {
            Text("No chats in \(currentEnvironmentScope.label(environmentOptions))").textFont(16, weight: .semibold).foregroundStyle(MStyle.fg)
            Text("Choose another environment.").textFont(14).foregroundStyle(MStyle.muted)
            Button("Reset chat filters") { resetThreadFilters() }.textFont(14).padding(.top, 4)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity).padding(.top, 80).padding(.horizontal, 40)
        .listRowBackground(Color.clear).listRowSeparator(.hidden)
    }

    private var filterChips: some View {
        let projectName = store.shell?.projects.first { $0.id == projectScope }?.name
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // [ui-mode] Environment and project filters, and multi-select: advanced only.
                if uiMode == .advanced {
                Menu {
                    Picker("Environment", selection: environmentChoice) {
                        Text(ThreadEnvironmentScope.allLabel).tag(String?.none)
                        ForEach(environmentOptions) { e in Text(e.name).tag(String?.some(e.id)) }
                    }
                    .pickerStyle(.inline)
                } label: { chip(currentEnvironmentScope.label(environmentOptions), chevron: true) }
                .accessibilityLabel("Filter chats by environment")
                Menu {
                    Picker("Project", selection: $projectScope) {
                        Text("All projects").tag("all")
                        ForEach(MobileProjectOrder.byActivity(store.shell, settled: store.settledThreads)) { p in Text(p.name).tag(p.id) }
                    }
                    .pickerStyle(.inline)
                } label: { chip(projectName ?? "All projects", chevron: true) }
                .accessibilityLabel("Filter chats by project")
                }
                if projectScope != "all" || !currentEnvironmentScope.isAll {
                    // Simple mode hides the menus: a filter kept from advanced mode shows by name, never a bare x.
                    let active = [projectScope != "all" ? (projectName ?? "Project") : nil, currentEnvironmentScope.isAll ? nil : currentEnvironmentScope.label(environmentOptions)].compactMap { $0 }.joined(separator: ", ")
                    Button { resetThreadFilters() } label: {
                        if uiMode == .advanced {
                            Image(systemName: "xmark.circle.fill").glyphFont(18).foregroundStyle(MStyle.muted)
                                .frame(width: 32, height: 32)
                        } else {
                            chip(active, icon: "xmark.circle.fill", selected: true)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear filter").accessibilityValue(active).accessibilityHint("Shows every chat again")
                    .accessibilityIdentifier("fd.chats.clearFilter")
                }
                if uiMode == .advanced || selecting {
                Button {
                    withAnimation(MobileMotion.snappy) { selecting.toggle(); selection = [] }
                } label: { chip("Select", icon: "checkmark.circle", selected: selecting) }
                .buttonStyle(.plain)
                .accessibilityLabel(selecting ? "Cancel selection" : "Select chats")
                }
                // ArchivedThreadsScreen. iPhone: in the More menu of the header, not a chip here
                // (UI reference audit 2026-12-19, item 7). The iPad sidebar has no More menu: it keeps the chip.
                if sidebar {
                    Button { showArchived = true } label: {
                        chip(store.archivedThreadIds.isEmpty ? "Archived chats" : "Archived chats \(store.archivedThreadIds.count)", icon: "archivebox")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Archived chats")
                }
            }
            .padding(.horizontal, 20)
        }
        .scrollClipDisabled()
        // Première ligne de la liste, juste sous l'en-tête transparent : la liste suit sans vide.
        .padding(.top, 4)
        .padding(.bottom, 8)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func chip(_ title: String, icon: String? = nil, chevron: Bool = false, selected: Bool = false) -> some View {
        HStack(spacing: 6) {
            if let icon { Image(systemName: icon).glyphFont(14) }
            Text(title).textFont(15).lineLimit(1)
            if chevron { Image(systemName: "chevron.down").glyphFont(11, weight: .semibold) }
        }
        .foregroundStyle(selected ? MStyle.fg : MStyle.muted)
        .padding(.horizontal, 11)
        .frame(minHeight: 29)
        .background(selected ? MStyle.primary.opacity(0.35) : MStyle.chip, in: Capsule())
        .overlay(Capsule().stroke(MStyle.chipStrong, lineWidth: 1))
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
                // [ui-mode] Shared empty state (FondationUI).
                FEmptyState("No chats yet", systemImage: "bubble.left.and.bubble.right",
                            message: "Start one with New chat.", action: ("New chat", onCompose))
            } else if !query.isEmpty {
                // V2ListEmpty : recherche des messages en cours, échec, ou aucun résultat.
                MobileThreadSearchEmptyState(phase: messageSearch.phase, query: query.trimmingCharacters(in: .whitespaces))
                    .padding(.top, -80)
            } else {
                // HomeScreen v2ScopedProjectGroup : titre au nom du projet, puis la consigne.
                let name = store.shell?.projects.first { $0.id == projectScope }?.name
                Text(name.map { "No chats in \($0)" } ?? "No chats in this project").textFont(16, weight: .semibold).foregroundStyle(MStyle.fg)
                Text("Choose another project or create a new chat.").textFont(14).foregroundStyle(MStyle.muted)
                Button("Reset chat filters") { resetThreadFilters() }.textFont(14).padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity).padding(.top, 80).padding(.horizontal, 40)
        .listRowBackground(Color.clear).listRowSeparator(.hidden)
    }

    // MARK: Rows

    /// Lignes actives avec les groupes (en-tête repliable, lignes du groupe sous un rail).
    @ViewBuilder
    private func activeEntries(_ items: [MobileListRowData]) -> some View {
        ForEach(MobileThreadGroups.entries(items)) { entry in
            switch entry {
            case .row(let r): rows([r])
            case .group(let name, let members):
                let collapsed = groupFolds.collapsed.contains(name)
                MobileThreadGroupHeader(
                    name: name, count: members.count,
                    pullRequestCount: Set(members.compactMap(\.pullRequest)).count, // [w4] « Pull requests: N »
                    collapsed: collapsed,
                    active: members.contains { $0.thread.runState.isWorking || $0.status != nil },
                    onToggle: { withAnimation(MobileMotion.snappy) { groupFolds.toggle(name) } },
                    onRename: { groupRenameText = name; groupRename = name },
                    onUngroup: { ungrouping = name })
                .listRowInsets(EdgeInsets())
                .listRowBackground(MStyle.screen)
                .listRowSeparator(.hidden)
                if !collapsed { rows(members, rail: true) }
            }
        }
    }

    private func rows(_ items: [MobileListRowData], rail: Bool = false, style: MobileChatRowContext? = nil) -> some View {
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
                Group {
                    if let style {
                        MobileChatRow(data: row, context: style, selecting: selecting, selected: selection.contains(row.id),
                                      onOpenIssues: { openIssues(row) })
                            .equatable()
                    } else {
                        MobileListRow(data: row, selecting: selecting, selected: selection.contains(row.id),
                                      onOpenIssues: { openIssues(row) })
                            .equatable()
                    }
                }
                    .padding(.leading, rail ? 14 : 0)
                    .overlay(alignment: .leading) { if rail { MobileThreadGroupRail(last: row.id == items.last?.id) } }
                    .mobileZoomSource(.thread(row.thread.id), background: MStyle.screen) // [motion] la ligne s'agrandit en fil
            }
            .buttonStyle(MobileRowPressStyle())
            .listRowInsets(EdgeInsets())
            .mobileSelectedRowBackground(selectedThreadId == row.id) // [iPad] ligne ouverte surlignée
            // Native UIKit separator (no SwiftUI overlay per row): 1 pt, inset 20 hairline.
            .listRowSeparator(row.shelf == .active && style == nil ? .visible : .hidden, edges: .bottom)
            .listRowSeparator(.hidden, edges: .top)
            .listRowSeparatorTint(MStyle.border)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 20 }
            .accessibilityLabel(row.accessibilityLabel)
            .accessibilityHint(rowHint(row))
            .e2eMarker("fd.sidebar.thread.\(row.thread.id)", value: row.thread.runState.kind) // E2E contract (scripts/e2e-user/CONTRACT.md)
            .accessibilityActions {
                if let issue = MobileThreadIssueLinks.label(row.issues) {
                    Button(issue) { openIssues(row) }
                }
                if row.status?.label == "Woke" {
                    Button("Dismiss Woke notification") { act(.wake, ids: [row.thread.id]) }
                }
            }
            // [swipe-ios26] Mail-style split: the primary action (Settle / Un-settle / Wake) leads,
            // Archive + the secondary action trail, at most two buttons per edge so the row never clips.
            // Icon-only: the system draws compact Mail-style glyph buttons; each keeps its accessibility label.
            // [ui-mode] Simple: Pin leads, Archive and Delete trail; the menu keeps Pin, Rename, Archive, Delete.
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if !selecting { (uiMode == .advanced ? AnyView(leadingSwipe(row)) : AnyView(pinSwipe(row.thread))).labelStyle(.iconOnly) }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                if !selecting { (uiMode == .advanced ? AnyView(swipe(row)) : AnyView(simpleSwipe(row.thread))).labelStyle(.iconOnly) }
            }
            .contextMenu { if !selecting { if uiMode == .advanced { contextMenu(row) } else { simpleContextMenu(row) } } }
        }
    }

    /// resolveThreadListV2SwipeActions, leading edge: the primary action (swipe right, full swipe runs it).
    @ViewBuilder
    private func leadingSwipe(_ row: MobileListRowData) -> some View {
        let t = row.thread
        switch row.shelf {
        case .settled:
            Button { act(.unsettle, ids: [t.id]) } label: { Label("Un-settle", systemImage: "arrow.uturn.backward") }
                .tint(MobileSwipeTint.neutral)
                .accessibilityLabel("Un-settle \(t.title)")
        case .snoozed:
            Button { act(.wake, ids: [t.id]) } label: { Label("Wake", systemImage: "alarm") }
                .tint(MobileSwipeTint.wake)
                .accessibilityLabel("Wake \(t.title) now")
        default:
            // [w4] Réglages > Thread rows > Swipe actions : Full swipe.
            configuredSwipe(W4ThreadSwipe.full, t)
        }
    }

    /// Trailing edge (swipe left): Archive outermost (full swipe), then the secondary action (Snooze / Delete).
    @ViewBuilder
    private func swipe(_ row: MobileListRowData) -> some View {
        let t = row.thread
        switch row.shelf {
        case .settled:
            // [ios-parity2] Archive : hors de l'étagère Settled, gardé dans « Archived threads ».
            archiveSwipe(t)
            if MobileBulkPlan.canSnooze(t) { snoozeSwipe(t) } else { deleteSwipe(t) }
        case .snoozed:
            if MobileBulkPlan.canSnooze(t) { snoozeSwipe(t) } else { deleteSwipe(t) }
        default:
            // Thread.archive : un fil au travail est refusé par le démon, on ne le propose pas.
            if !t.runState.isWorking && !t.runState.isAwaitingInput { archiveSwipe(t) }
            // [w4] Second button.
            configuredSwipe(W4ThreadSwipe.secondary, t)
        }
    }

    /// [ui-mode] Simple mode, leading edge: Pin or Unpin.
    @ViewBuilder
    private func pinSwipe(_ t: ThreadSummary) -> some View {
        if t.pinned == true {
            Button { act(.unpin, ids: [t.id]) } label: { Label("Unpin", systemImage: "pin.slash") }
                .tint(MobileSwipeTint.pin)
                .accessibilityLabel("Unpin \(t.title)")
        } else {
            Button { act(.pin, ids: [t.id]) } label: { Label("Pin", systemImage: "pin") }
                .tint(MobileSwipeTint.pin)
                .accessibilityLabel("Pin \(t.title)")
        }
    }

    /// [ui-mode] Simple mode, trailing edge: Archive (full swipe), then Delete.
    @ViewBuilder
    private func simpleSwipe(_ t: ThreadSummary) -> some View {
        if !t.runState.isWorking && !t.runState.isAwaitingInput { archiveSwipe(t) }
        deleteSwipe(t)
    }

    /// [ui-mode] Simple long-press menu: Pin, Rename, Archive, Delete.
    @ViewBuilder
    private func simpleContextMenu(_ row: MobileListRowData) -> some View {
        let t = row.thread
        if t.pinned == true {
            Button { act(.unpin, ids: [t.id]) } label: { Label("Unpin", systemImage: "pin.slash") }
        } else {
            Button { act(.pin, ids: [t.id]) } label: { Label("Pin", systemImage: "pin") }
        }
        Button { renameText = t.title; renaming = t } label: { Label("Rename", systemImage: "square.and.pencil") }
        if !t.runState.isWorking && !t.runState.isAwaitingInput {
            Button { archive([t.id]) } label: { Label("Archive", systemImage: "archivebox") }
        }
        Button(role: .destructive) { deleting = t } label: { Label("Delete", systemImage: "trash") }
    }

    private func archiveSwipe(_ t: ThreadSummary) -> some View {
        Button { archive([t.id]) } label: { Label("Archive", systemImage: "archivebox") }
            .tint(MobileSwipeTint.archive)
            .accessibilityLabel("Archive \(t.title)")
    }

    /// Bouton d'une action choisie dans Swipe actions.
    @ViewBuilder
    private func configuredSwipe(_ action: W4ThreadSwipe, _ t: ThreadSummary) -> some View {
        switch action {
        case .settle:
            Button { act(.settle, ids: [t.id]) } label: { Label("Settle", systemImage: "checkmark") }
                .tint(MobileSwipeTint.settle)
                .accessibilityLabel("Settle \(t.title)")
        case .snooze:
            if MobileBulkPlan.canSnooze(t) { snoozeSwipe(t) } else { deleteSwipe(t) }
        case .pin:
            if t.pinned == true {
                Button { act(.unpin, ids: [t.id]) } label: { Label("Unpin", systemImage: "pin.slash") }
                    .tint(MobileSwipeTint.pin)
                    .accessibilityLabel("Unpin \(t.title)")
            } else {
                Button { act(.pin, ids: [t.id]) } label: { Label("Pin", systemImage: "pin") }
                    .tint(MobileSwipeTint.pin)
                    .accessibilityLabel("Pin \(t.title)")
            }
        case .copyThread:
            Button {
                MobileCopy.copy(t.title, failureTitle: "Failed to copy chat", retry: "Try copying this chat again.")
            } label: { Label("Copy", systemImage: "doc.on.doc") }
                .tint(MobileSwipeTint.neutral)
                .accessibilityLabel("Copy chat \(t.title)")
        case .markUnread:
            Button { MobileThreadVisits.shared.markUnread(t.id) } label: { Label("Unread", systemImage: "envelope.badge") }
                .tint(MobileSwipeTint.unread)
                .accessibilityLabel("Mark unread \(t.title)")
        }
    }

    /// Thread-swipe-actions : sans Snooze, l'action secondaire est Delete (confirmation « Delete <titre>? »).
    private func deleteSwipe(_ t: ThreadSummary) -> some View {
        Button(role: .destructive) { deleting = t } label: { Label("Delete", systemImage: "trash") }
            .accessibilityLabel("Delete \(t.title)")
    }

    private func snoozeSwipe(_ t: ThreadSummary) -> some View {
        Button { snoozeChooser = t } label: { Label("Snooze", systemImage: "clock") }
            .tint(MobileSwipeTint.snooze)
            .accessibilityLabel("Choose when to snooze \(t.title)")
    }

    /// [ios-parity2] Un fil au travail est refusé, le reste part dans les archives.
    private func archive(_ ids: [String]) {
        selecting = false; selection = []
        Task {
            let r = await store.archiveThreads(ids)
            Self.reportFailures(r, single: "Could not archive chat", plural: { n in "Could not archive \(n) chats" },
                                retry: { ids in archive(ids) })
            // What was archived comes back from the undo bar.
            guard !r.done.isEmpty else { return }
            withAnimation(MobileMotion.snappy) {
                undo = MobileUndoNotice(kind: .archived, threads: r.done.map { ($0, nil) })
            }
        }
    }

    /// Deletes for good, then says what happened: "Chat deleted", or why some could not be.
    private func delete(_ ids: [String]) {
        selecting = false; selection = []
        Task {
            var failures: [String: String] = [:]
            for id in ids {
                if let e = await store.deleteThreadPermanently(id) { failures[id] = e }
            }
            if let selected = store.selectedThreadId, ids.contains(selected), failures[selected] == nil {
                store.selectedThreadId = nil
                store.currentPage = nil
            }
            let deleted = ids.count - failures.count
            if deleted > 0 {
                MobileToastCenter.shared.success(deleted == 1 ? "Chat deleted" : "Deleted \(deleted) chats")
            }
            Self.reportFailures(ThreadBulkResult(failures: failures), single: "Could not delete chat",
                                plural: { n in "Could not delete \(n) chats" }, retry: { ids in delete(ids) })
        }
    }

    /// Un seul échec garde le titre de l'action, plusieurs sont comptés ; le premier message suit.
    /// `retry` gets the ids that failed, and the alert offers Try again for them.
    static func reportFailures(_ r: ThreadBulkResult, single: String, plural: (Int) -> String,
                               retry: (@MainActor ([String]) -> Void)? = nil) {
        guard let first = r.failures.values.sorted().first else { return }
        let failed = r.failures.keys.sorted()
        let title = r.failures.count == 1 ? single : plural(r.failures.count)
        if let retry {
            MobileThreadPRLinks.alert(title, first, retry: { retry(failed) })
        } else {
            MobileThreadPRLinks.alert(title, first)
        }
    }

    /// Long-press menu, order of the build: Settle, Snooze, Pin, Select, Rename, More, Delete.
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
        // Titre écrit par le modèle de génération de texte (thread_titles.rs), repli sur le premier message.
        Button {
            Task {
                let r = await store.regenerateThreadTitles([t.id])
                Self.reportFailures(r, single: "Could not regenerate title") { n in "Could not regenerate \(n) titles" }
            }
        } label: { Label("Regenerate title", systemImage: "arrow.clockwise") }
        Menu {
            // [w4] More → Add to group, ou More → Group pour un fil déjà groupé (réglage Labs).
            if row.shelf != .settled {
                MobileThreadGroupMenuItems(
                    thread: t, groups: MobileThreadGroups.names(store.shell),
                    onJoin: { g in Task { await MobileThreadGroups.setGroup(store, ids: [t.id], name: g) } },
                    onNew: { newGroupText = ""; newGroupFor = t },
                    onRemove: { Task { await MobileThreadGroups.setGroup(store, ids: [t.id], name: "") } })
            }
            Button { MobileThreadVisits.shared.markUnread(t.id) } label: { Label("Mark unread", systemImage: "envelope.badge") }
            // [threads-A] Organize-menu : Move to project…, Turn into project, Arrange threads…, Move up / down.
            let pinnedOrder: [String]? = row.shelf == .active && t.pinned == true
                ? MobileThreadArrange.pinned(store.shell, nowMs: Int64(Date().timeIntervalSince1970 * 1000)).map(\.id) : nil
            MobileThreadAOrganizeMenu(
                thread: t, canTurnIntoProject: MobileThreadAOrganizeMenu.canTurn(t, shell: store.shell),
                pinnedOrder: pinnedOrder, showsArrange: row.shelf != .snoozed,
                onMoveToProject: { moveWorkspace = t },
                onTurnIntoProject: { Task { turnFailure = await MobileThreadATurnIntoProject.run(store: store, threadId: t.id) } },
                onArrange: { arranging = true },
                onReorder: { order in Task { _ = await store.reorderThreads(section: "pinned", threadIds: order) } })
            // [threads-B1] « New thread on branch » : brouillon du projet, la branche du fil est checkoutée d'abord.
            if let b = t.branch, !b.isEmpty {
                Button {
                    MobileThreadB1BranchCheckout.shared.pending = (t.projectId, b)
                    NotificationCenter.default.post(name: .mobilePRStartThread, object: nil, userInfo: ["projectId": t.projectId, "text": ""])
                } label: { Label("New chat on branch", systemImage: "arrow.triangle.branch") }
            }
            // "continue-elsewhere" : feuille ThreadHandoff (MobileThreadHandoff.swift). The main chat stays on its machine (#28).
            if !MainChat.isMain(t) { Button { handoff = t } label: { Label("Continue on another machine", systemImage: "arrow.up.forward.app") } }
            Button {
                // [ios-parity2] Le presse-papiers est relu, échec signalé.
                MobileCopy.copy(t.title, failureTitle: "Failed to copy chat", retry: "Try copying this chat again.")
            } label: { Label("Copy chat", systemImage: "text.bubble") }
            Button { MobileCopy.copy(t.id) } label: { Label("Copy chat ID", systemImage: "doc.on.doc") }
            MobileThreadAAutoSettleMenu(thread: t) { never in Task { await store.setThreadAutoSettle(t.id, disabled: never) } }
            // Fondation : sauvegarde des conversations (Réglages > Customize > Memory).
            let excluded = ConversationMemoryModel.shared.isThreadExcluded(t.id)
            Button {
                Task {
                    if ConversationMemoryModel.shared.status == nil { await ConversationMemoryModel.shared.load(store.baseURL) }
                    await ConversationMemoryModel.shared.setThreadExcluded(t.id, !excluded)
                }
            } label: { Label(excluded ? "Include in backup" : "Exclude from backup", systemImage: excluded ? "externaldrive.badge.plus" : "externaldrive.badge.xmark") }
        } label: { Label("More", systemImage: "ellipsis") }
        Button(role: .destructive) { deleting = t } label: { Label("Delete", systemImage: "trash") }
    }

    private func shelf(_ label: String, count: Int, expanded: Binding<Bool>) -> some View {
        Button { withAnimation(MobileMotion.snappy) { expanded.wrappedValue.toggle() } } label: {
            HStack(spacing: 8) {
                Text(label).modifier(MobileSectionTitleStyle()).frame(maxWidth: .infinity, alignment: .leading)
                Text("\(count)").textFont(13).monospacedDigit()
                Image(systemName: "chevron.down").glyphFont(12)
                    .rotationEffect(.degrees(expanded.wrappedValue ? 0 : -90))
            }
            .foregroundStyle(MStyle.muted)
            .padding(.horizontal, 20)
            .frame(minHeight: 32)
            .padding(.top, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
        .listRowBackground(MStyle.screen)
        .listRowSeparator(.hidden)
        .accessibilityLabel("\(count) \(label.lowercased()) chat\(count == 1 ? "" : "s")")
        .accessibilityHint(expanded.wrappedValue ? "Collapses the \(label.lowercased()) chats." : "Expands the \(label.lowercased()) chats.")
    }

    // MARK: Actions + undo (ThreadUndoNotice.tsx)

    enum Action { case settle, unsettle, snooze(Date), wake, pin, unpin }

    private func act(_ action: Action, ids: [String]) {
        guard !ids.isEmpty else { return }
        Haptics.play(.swipe) // swipe, menu or bulk: one firm confirm (IOS-7)
        let threads = ids.compactMap { id in store.shell?.activeThreads.first { $0.id == id } ?? store.settledThreads.first { $0.id == id } }
        Task {
            var settleFailures: [String: String] = [:]
            for id in ids {
                switch action {
                case .settle:
                    // [ios-parity2] « Could not settle N threads » si le démon refuse.
                    if let e = await store.settleThreadReporting(id) { settleFailures[id] = e }
                case .unsettle: await store.settleThread(id, settled: false)
                case .snooze(let d): await store.snoozeThread(id, until: d)
                case .wake: await store.snoozeThread(id, until: nil)
                case .pin: await store.updateThread(threadId: id, pinned: true)
                case .unpin: await store.updateThread(threadId: id, pinned: false)
                }
            }
            if case .settle = action {
                await store.refreshShell()
                await store.refreshSettledThreads()
                Self.reportFailures(ThreadBulkResult(failures: settleFailures), single: "Could not settle chat",
                                    plural: { n in "Could not settle \(n) chats" }, retry: { ids in act(.settle, ids: ids) })
            }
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
            withAnimation(MobileMotion.snappy) {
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
            // A bulk delete can't be undone: it asks first, like the single delete.
            bulkDeleting = plan.delete
        case .archive:
            archive(plan.archive)
        case .regenerateTitles:
            let ids = plan.regenerateTitle
            selecting = false; selection = []
            Task {
                let r = await store.regenerateThreadTitles(ids)
                Self.reportFailures(r, single: "Could not regenerate title") { n in "Could not regenerate \(n) titles" }
            }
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
            case .archived: break
            }
        }
        if notice.kind == .archived {
            let r = await store.archiveThreads(notice.threads.map(\.0), archived: false)
            Self.reportFailures(r, single: "Could not restore chat") { n in "Could not restore \(n) chats" }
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
    /// Settings > Thread rows: items hidden there are not drawn.
    @AppStorage(MobilePref.threadRowLayout.key) private var rowLayoutRaw = ""
    @Environment(\.dynamicTypeSize) private var typeSize

    nonisolated static func == (a: MobileListRow, b: MobileListRow) -> Bool {
        a.data == b.data && a.selecting == b.selecting && a.selected == b.selected
    }

    var body: some View {
        let t = data.thread
        let compact = data.shelf == .settled || data.shelf == .snoozed
        let shows = MobileThreadRowShows.layout(rowLayoutRaw)
        HStack(alignment: .top, spacing: 12) {
            if selecting {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .glyphFont(20)
                    .foregroundStyle(selected ? MStyle.primary : MStyle.tertiary)
                    .frame(height: 24)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if shows.shows("projectIcon") {
                        Group {
                            if let name = data.projectName { MobileScreensProjectIcon(projectId: t.projectId, name: name, size: 20) } else { NoProjectGlyph(size: 20) }
                        }
                        .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 5 }
                    }
                    Text(t.title)
                        .textFont(ReadingMetrics.mobileListTitle)
                        .foregroundStyle(MStyle.fg)
                        .lineLimit(selecting ? max(2, data.titleLines) : data.titleLines)
                        .threadTitleFade(t.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if t.pinned == true {
                        Image(systemName: "pin").glyphFont(11).foregroundStyle(MStyle.tertiary)
                    }
                    if t.runState.isWorking { MobileThreadHostPressureIcon(threadId: t.id) }
                    if !typeSize.isAccessibilitySize { trailing(showsTime: shows.shows("time")) }
                }
                .frame(minHeight: 24)
                if typeSize.isAccessibilitySize { trailing(showsTime: shows.shows("time")) } // the title keeps the width
                if !compact {
                    HStack(spacing: 8) {
                        if let error = data.error {
                            Text(error).textFont(13).foregroundStyle(MStyle.danger).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if !data.issues.isEmpty { MobileThreadAIssueChip(links: data.issues, onOpen: onOpenIssues) }
                        if let pr = data.pullRequest, shows.shows("pullRequest") {
                            HStack(spacing: 4) {
                                MobileTabGlyph.pullRequest.resizable().scaledToFit().frame(width: 13, height: 13)
                                Text("\(pr)").textFont(14).monospacedDigit()
                            }
                            .foregroundStyle(data.pullRequestState == "merged" ? MStyle.indigo : data.pullRequestState == "closed" ? MStyle.danger : MStyle.emerald)
                            .padding(.vertical, 6).padding(.horizontal, 4)
                            .contentShape(Rectangle())
                            // La pastille ouvre la PR (tap prioritaire sur la ligne).
                            .highPriorityGesture(TapGesture().onEnded {
                                NotificationCenter.default.post(name: .mobileOpenThreadPR, object: nil,
                                                                userInfo: ["number": pr, "projectId": t.projectId])
                            })
                            .padding(.vertical, -6).padding(.horizontal, -4)
                            .accessibilityLabel("Pull request \(pr)")
                        }
                        if shows.shows("provider") { MobileInstanceLogo(instanceId: t.providerInstanceId, size: 15).opacity(0.75) }
                    }
                    .padding(.leading, shows.shows("projectIcon") ? 28 : 0)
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

    /// Status, or the time when there is none (unless Thread rows hides the time).
    @ViewBuilder
    private func trailing(showsTime: Bool) -> some View {
        if data.shelf == .snoozed {
            HStack(spacing: 4) {
                Image(systemName: "alarm").glyphFont(13)
                Text(data.timeLabel).textFont(15)
            }
            .foregroundStyle(MStyle.sky)
        } else if let s = data.status {
            HStack(spacing: 4) {
                Image(systemName: s.symbol).glyphFont(13, weight: .semibold)
                if let start = s.timerStartMs {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text("\(s.label) \(Self.workingDuration(Int64(ctx.date.timeIntervalSince1970 * 1000) - start))")
                            .textFont(15, weight: .bold).monospacedDigit()
                    }
                } else {
                    Text(s.label).textFont(15, weight: .bold)
                }
            }
            .foregroundStyle(s.color)
        } else if showsTime {
            Text(data.timeLabel).textFont(15).foregroundStyle(MStyle.tertiary)
        }
    }

    /// formatWorkingDurationLabel: the shared coarse duration (ElapsedFormat.short).
    static func workingDuration(_ ms: Int64) -> String { ElapsedFormat.short(Int(max(0, ms / 1000))) }
}

/// [ios-parity2] Fils dont l'objectif est actif (GET /api/threads/goals/active) : statut « Goal » au lieu de « Working ».
@MainActor @Observable
final class MobileThreadGoalIndex {
    static let shared = MobileThreadGoalIndex()
    private(set) var active: Set<String> = []

    func refresh(_ base: URL) async {
        guard let (d, r) = try? await DaemonClient.shared.data(from: base.appendingPathComponent("api/threads/goals/active")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let ids = o["thread_ids"] as? [String] else { return }
        let set = Set(ids)
        if set != active { active = set }
    }
}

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
                if let error { Text(error).textFont(13).foregroundStyle(MStyle.danger) }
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
        .mobileColorScheme()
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
            FGroupedList {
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
        .mobileColorScheme()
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
        return FStyle.hex(palette[Int(index)])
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

/// [swipe-ios26] Native swipe-action tints (Mail / Messages): UIKit system colors adapt to light and dark,
/// stay legible under white glyphs and read the same in every Fondation theme (Claude, Codex, default).
enum MobileSwipeTint {
    static let settle = Color(uiColor: .systemGreen)
    static let snooze = Color(uiColor: .systemOrange)
    static let archive = Color(uiColor: .systemIndigo)
    static let wake = Color(uiColor: .systemBlue)
    static let unread = Color(uiColor: .systemBlue)
    static let pin = Color(uiColor: .systemTeal)
    static let neutral = Color(uiColor: .systemGray)
}
