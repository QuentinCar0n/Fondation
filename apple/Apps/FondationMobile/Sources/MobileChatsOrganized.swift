import SwiftUI
import UIKit
import FondationKit

// Chats list organised in two levels (design/chat-list, variant A):
// Pinned (if any), Chats (standalone threads, no project), then Projects: one compact row per
// project with its 3 latest threads inline and "Show all N", which opens the project scope.
// Grouping comes from FondationKit ThreadListOrder.organize, the same model as the Mac sidebar.

/// Where a compact row is drawn: the status column under a project icon is wider, a flat row
/// (pinned, search, shelves) names its project on the second line.
enum MobileChatRowContext: Equatable { case chats, project, flat }

struct MobileChatsProjectSection: Identifiable {
    let project: Project
    let rows: [MobileListRowData]
    let lastActivityMs: Int64
    /// Name of a group of several projects of one repository (Project grouping), nil for one project.
    var title: String? = nil
    var id: String { project.id }
}

/// Sections of the organised list, computed once per render outside the row bodies.
struct MobileChatsSections {
    static let chatsPreview = 5
    static let projectPreview = 3
    static let chatsKey = "__chats__"

    /// Search results: one flat list (rows name their project).
    var flat: [MobileListRowData]?
    /// Project filter chip set: that project's whole list.
    var scoped: MobileChatsProjectSection?
    var pinned: [MobileListRowData] = []
    var chats: [MobileListRowData] = []
    var projects: [MobileChatsProjectSection] = []

    var isEmpty: Bool { (flat?.isEmpty ?? true) && (scoped?.rows.isEmpty ?? true) && pinned.isEmpty && chats.isEmpty && projects.isEmpty }

    @MainActor
    init(_ model: MobileChatsListModel, shell: ShellSnapshot?, settled: [ThreadSummary], scope: String, query: String,
         groups: MobileProjectGroups = MobileProjectGroups()) {
        // Working threads stay in their chat or project (status glyph), no separate Working shelf here.
        let all = model.active + model.working
        let byId = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func rows(_ threads: [ThreadSummary], _ context: MobileChatRowContext) -> [MobileListRowData] {
            threads.compactMap { byId[$0.id] }.map { MobileChatRowMetrics.sized($0, context) }
        }
        if !query.trimmingCharacters(in: .whitespaces).isEmpty {
            flat = all.map { MobileChatRowMetrics.sized($0, .flat) }
            return
        }
        let projects = MobileProjectOrder.byActivity(shell, settled: settled)
        if scope != "all" {
            if let p = projects.first(where: { $0.id == scope }) {
                let rs = rows(ThreadListOrder.active(all.map(\.thread)), .project)
                scoped = MobileChatsProjectSection(project: p, rows: rs, lastActivityMs: rs.map(\.thread.updatedAtMs).max() ?? p.updatedAtMs,
                                                   title: groups.name(of: p.id))
            }
            return
        }
        // Pinned rows in the shared pin order (ThreadListOrder.pinned, same as the Mac sidebar): `all`
        // puts working threads after the others, so the model order alone moved a working pin down.
        pinned = rows(ThreadListOrder.pinned(all.map(\.thread).filter { $0.pinned == true }), .flat)
        let organized = ThreadListOrder.organize(all.filter { $0.thread.pinned != true }.map(\.thread), projects: projects)
        chats = rows(organized.chats, .chats)
        // Project grouping: the projects of one repository show as one section.
        self.projects = groups.merge(organized.projects.map { g in
            MobileChatsProjectSection(project: g.project, rows: rows(g.threads, .project), lastActivityMs: g.lastActivityMs)
        })
    }
}

/// Width of the chats list, measured on the list (`onGeometryChange`), not the screen. Observable:
/// the row metrics read during the list body, so a new width rebuilds the rows. 390 until measured.
@MainActor @Observable final class MobileChatsListWidth {
    static let shared = MobileChatsListWidth()
    var width: CGFloat = 390
}

/// Fixed row heights (constant list cell heights while scrolling): one title line by default,
/// two only with Settings > Thread rows > Title "Wrap to two lines" and a title that does not fit.
/// 56 pt at the default text size; both lines and the row grow with the text (`Font.scaled`). At the
/// accessibility text sizes the row is as tall as its title, which wraps instead of being cut (#21).
@MainActor
enum MobileChatRowMetrics {
    static let titleSize: CGFloat = ReadingMetrics.mobileListTitle
    static var subtitleHeight: CGFloat { ScaledSize.of(16) }
    static var oneLine: CGFloat { 56 + ScaledSize.of(titleSize) * 1.2 - titleSize * 1.2 + subtitleHeight - 16 }
    private static var titleFont: UIFont { .systemFont(ofSize: ScaledSize.of(titleSize)) }
    private static var widthCache: [String: CGFloat] = [:]

    /// The accessibility text sizes, where one line holds two words.
    static var large: Bool { UIApplication.shared.preferredContentSizeCategory.isAccessibilityCategory }
    /// Two lines when asked in Settings.
    static var wraps: Bool { UserDefaults.standard.string(forKey: MobilePref.titleForm.key) == "wrap" }

    /// Most lines a title may take: six hold a long title at the largest size.
    static func titleLimit(large: Bool, wraps: Bool) -> Int { large ? 6 : wraps ? 2 : 1 }

    static func sized(_ row: MobileListRowData, _ context: MobileChatRowContext) -> MobileListRowData {
        var r = row
        let large = large
        guard UIDevice.current.userInterfaceIdiom == .phone, !large else {
            r.rowHeight = nil
            r.titleLines = titleLimit(large: large, wraps: wraps)
            return r
        }
        var lines = 1
        if wraps {
            // Padding 20 + 20, status column, spacing, provider mark 14 + 6, pin and host pressure marks.
            var available = MobileChatsListWidth.shared.width - 40 - (context == .project ? 24 + 12 : 12 + 10) - 20
            if r.thread.pinned == true && context != .flat { available -= 16 }
            if r.thread.runState.isWorking { available -= 22 }
            if width(r.thread.title) > available { lines = 2 }
        }
        r.titleLines = lines
        r.rowHeight = oneLine + (lines == 2 ? ceil(titleFont.lineHeight) : 0)
        return r
    }

    private static func width(_ text: String) -> CGFloat {
        let font = titleFont, key = "\(font.pointSize)|\(text)"
        if let w = widthCache[key] { return w }
        if widthCache.count > 4000 { widthCache.removeAll() }
        let w = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        widthCache[key] = w
        return w
    }
}

// MARK: - Compact thread row

/// Title on one line, one secondary line (status, time, project, error, PR), status as a small
/// glyph in the leading column, provider mark small at the trailing edge. No project icon.
struct MobileChatRow: View, Equatable {
    let data: MobileListRowData
    let context: MobileChatRowContext
    var selecting = false
    var selected = false
    var onOpenIssues: () -> Void = {}
    /// Settings > Thread rows: items hidden there are not drawn (no project icon in this row).
    @AppStorage(MobilePref.threadRowLayout.key) private var rowLayoutRaw = ""
    private var shows: MSRowLayoutModel { MobileThreadRowShows.layout(rowLayoutRaw) }
    @Environment(\.mobileDefaultProviders) private var defaultProviders
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Provider mark only when the chat runs on another provider than its project's default
    /// (minimal list, 2026-12-19): the same mark on every row said nothing.
    private var showsProvider: Bool {
        guard shows.shows("provider") else { return false }
        guard let usual = defaultProviders[data.thread.projectId], !usual.isEmpty else { return true }
        return usual != data.thread.providerInstanceId
    }

    nonisolated static func == (a: MobileChatRow, b: MobileChatRow) -> Bool {
        a.data == b.data && a.context == b.context && a.selecting == b.selecting && a.selected == b.selected
    }

    var body: some View {
        let t = data.thread
        // Chats and flat rows hang their status mark in the margin (as Mail's unread dot): the
        // title starts at 20 pt, the leading edge of the section headers above it, instead of a
        // third column at 42 pt between the headers (20) and the project chats (56).
        let hanging = context != .project && !selecting
        HStack(alignment: .center, spacing: context == .project ? 12 : hanging ? 4 : 10) {
            Group {
                if selecting {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .glyphFont(18)
                        .foregroundStyle(selected ? MStyle.primary : MStyle.tertiary)
                } else {
                    MobileChatStatusGlyph(status: data.status)
                }
            }
            .frame(width: context == .project || selecting ? 24 : 12)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(t.title)
                        .textFont(MobileChatRowMetrics.titleSize)
                        .foregroundStyle(MStyle.fg)
                        .lineLimit(selecting ? max(2, data.titleLines) : data.titleLines)
                        .threadTitleFade(t.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if t.pinned == true && context != .flat {
                        Image(systemName: "pin.fill").glyphFont(10).foregroundStyle(MStyle.tertiary)
                    }
                    if t.runState.isWorking { MobileThreadHostPressureIcon(threadId: t.id) }
                    if showsProvider { MobileInstanceLogo(instanceId: t.providerInstanceId, size: 14).opacity(0.7) }
                }
                subtitle
            }
        }
        // FADED_CARD_STYLE: Snoozed and Settled shelves stay at 55 %.
        .opacity(data.shelf == .snoozed || data.shelf == .settled ? 0.55 : 1)
        .padding(.leading, hanging ? 4 : 20).padding(.trailing, 20)
        // A row without a fixed height (iPad, accessibility text sizes) makes its own room.
        .padding(.vertical, data.rowHeight == nil || typeSize.isAccessibilitySize ? 10 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: selecting ? nil : data.rowHeight)
        .frame(minHeight: selecting ? MobileChatRowMetrics.oneLine : data.rowHeight == nil ? 44 : nil)
        .contentShape(Rectangle())
    }

    private var statusText: (String, Color)? {
        if data.shelf == .snoozed { return ("Snoozed \(data.timeLabel)", MStyle.sky) }
        if let e = data.error { return (e, MStyle.danger) }
        guard let s = data.status else { return nil }
        switch s.label {
        case "Done": return nil // a finished turn is the quiet default: the line keeps the time
        // The list says the Mac is offline once (title dot, banner): not again on every row.
        case "Connecting", "Reconnecting", "Offline": return nil
        case "Limited": return ("Usage limit", s.color)
        default: return (s.label, s.color)
        }
    }

    @ViewBuilder private var subtitle: some View {
        let t = data.thread
        HStack(spacing: 4) {
            if let s = data.status, let start = s.timerStartMs, data.error == nil {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text("\(s.label) \(MobileListRow.workingDuration(Int64(ctx.date.timeIntervalSince1970 * 1000) - start))")
                        .monospacedDigit()
                }
                .foregroundStyle(s.color)
            } else if let (text, color) = statusText {
                Text(text).foregroundStyle(color).textLines(1, large: 3).layoutPriority(-1)
            }
            if data.shelf != .snoozed && data.status?.timerStartMs == nil && shows.shows("time") {
                if statusText != nil { dot }
                Text(data.timeLabel).foregroundStyle(MStyle.muted).fixedSize()
            }
            if context == .flat, let name = data.projectName, t.projectId != Project.noProjectId {
                dot
                Text(name).foregroundStyle(MStyle.muted).textLines(1, large: 3)
            }
            Spacer(minLength: 0)
            if !data.issues.isEmpty { MobileThreadAIssueChip(links: data.issues, onOpen: onOpenIssues) }
            if let pr = data.pullRequest, shows.shows("pullRequest") { pullRequestChip(pr) }
        }
        .textFont(13)
        .frame(height: MobileChatRowMetrics.large ? nil : MobileChatRowMetrics.subtitleHeight)
    }

    /// Separator only, drawn as a shape: a "·" text was its own accessibility element, too thin for the
    /// contrast audit to measure, and noise for VoiceOver.
    private var dot: some View { Circle().fill(MStyle.tertiary).frame(width: 3, height: 3).padding(.horizontal, 1) }

    private func pullRequestChip(_ pr: UInt64) -> some View {
        HStack(spacing: 3) {
            MobileTabGlyph.pullRequest.resizable().scaledToFit().frame(width: 11, height: 11)
            Text("\(pr)").monospacedDigit()
        }
        .foregroundStyle(data.pullRequestState == "merged" ? MStyle.indigo : data.pullRequestState == "closed" ? MStyle.danger : MStyle.emerald)
        .padding(.vertical, 8).padding(.horizontal, 4)
        .contentShape(Rectangle())
        // The chip opens the PR (tap wins over the row).
        .highPriorityGesture(TapGesture().onEnded {
            NotificationCenter.default.post(name: .mobileOpenThreadPR, object: nil,
                                            userInfo: ["number": pr, "projectId": data.thread.projectId])
        })
        .padding(.vertical, -8).padding(.horizontal, -4)
        .accessibilityLabel("Pull request \(pr)")
    }
}

/// Status as a small mark, only for states that need attention: spinner while working, amber
/// dot when it needs you, red dot on failure, alarm when woken. A finished turn and a connection
/// state draw nothing (minimal list, 2026-12-19).
struct MobileChatStatusGlyph: View {
    let status: MobileListStatus?

    var body: some View {
        Group {
        switch status?.label {
        case "Working", "Goal", "Setting up":
            ProgressView().controlSize(.mini).tint(MStyle.sky)
        case FStatus.needsYou.label, "Limited", "Failed":
            Circle().fill(status?.color ?? MStyle.warning).frame(width: 8, height: 8)
        case "Woke":
            Image(systemName: "alarm").glyphFont(10, weight: .semibold).foregroundStyle(MStyle.sky)
        default:
            Color.clear.frame(width: 1, height: 1)
        }
        }
        // A fixed slot (12 or 24 pt): the mini spinner would grow past it at accessibility sizes.
        .dynamicTypeSize(...DynamicTypeSize.large)
    }
}

// MARK: - Section header, project row, show all

/// Small section title ("Pinned", "Chats", "Projects") with an optional fold chevron; New chat on long press.
struct MobileChatsSectionHeader: View {
    let title: String
    var count: Int?
    var collapsed: Bool?
    var onToggle: (() -> Void)?
    var onNew: (() -> Void)?
    var newLabel = "New chat"
    /// A control at the end of the header (iPhone "Recent": select and recent searches).
    var trailing: AnyView? = nil

    var body: some View {
        HStack(spacing: 6) {
            // A section that does not fold ("Pinned", "Projects") is a plain header, not a disabled
            // button: a disabled button dims its label below the contrast of the section title style.
            if let onToggle {
                Button(action: onToggle) { titleRow }
                    .buttonStyle(.plain)
                    .accessibilityLabel(accessibilityTitle)
                    .accessibilityValue(collapsed.map { $0 ? "Collapsed" : "Expanded" } ?? "")
            } else {
                titleRow
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(accessibilityTitle)
                    .accessibilityAddTraits(.isHeader)
            }
            if let trailing { trailing }
        }
        .padding(.leading, 20).padding(.trailing, 12)
        .padding(.top, 16)
        // New chat here: long press or the VoiceOver action (minimal list, 2026-12-19). The compose
        // button of the header already starts a chat, a "+" on every section repeated it.
        .contextMenu {
            if let onNew { Button(action: onNew) { Label(newLabel, systemImage: "square.and.pencil") } }
            if let onToggle, let collapsed {
                Button(action: onToggle) { Label(collapsed ? "Expand" : "Collapse", systemImage: collapsed ? "chevron.down" : "chevron.up") }
            }
        }
        .accessibilityActions { if let onNew { Button(newLabel, action: onNew) } }
    }

    private var accessibilityTitle: String { count.map { "\(title), \($0)" } ?? title }

    private var titleRow: some View {
        HStack(spacing: 6) {
            // NAV-7: one section title style. The count stays in the VoiceOver label only (minimal
            // list, 2026-12-19): "Projects 5" above five visible projects said nothing new.
            Text(title).modifier(MobileSectionTitleStyle())
            if let collapsed {
                Image(systemName: "chevron.right").glyphFont(10, weight: .semibold).foregroundStyle(MStyle.tertiary)
                    .rotationEffect(.degrees(collapsed ? 0 : 90))
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 32)
        .contentShape(Rectangle())
    }
}

/// Compact project row: icon, name, attention dot and fold chevron. Chat count and last activity
/// are in its accessibility label; New chat and Show all are in its long-press menu.
struct MobileProjectGroupRow: View {
    let section: MobileChatsProjectSection
    let collapsed: Bool
    /// nil: not foldable (scoped project screen).
    var onToggle: (() -> Void)?
    let onNewChat: () -> Void
    var onOpen: (() -> Void)?

    var body: some View {
        let p = section.project
        let name = section.title ?? p.name
        let dot = Self.attention(section.rows)
        HStack(spacing: 0) {
            Button { onToggle?() } label: {
                HStack(spacing: 12) {
                    MobileScreensProjectIcon(projectId: p.id, name: p.name, size: 24)
                    Text(name).textFont(ReadingMetrics.mobileListTitle, weight: .medium).foregroundStyle(MStyle.fg).multilineTextAlignment(.leading).textLines(1, large: 3)
                    if let dot { Circle().fill(dot.color).frame(width: 6, height: 6) }
                    Spacer(minLength: 4)
                }
                .textRow(height: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(onToggle == nil)
            .accessibilityLabel([name, "\(section.rows.count) chats", dot?.label, FStyle.relative(section.lastActivityMs)].compactMap { $0 }.joined(separator: ", "))
            .accessibilityValue(onToggle == nil ? "" : (collapsed ? "Collapsed" : "Expanded"))
            .accessibilityAction(named: "Show all chats") { onOpen?() }
            .accessibilityAction(named: "New chat in \(p.name)") { onNewChat() }
            .accessibilityIdentifier("fd.sidebar.project.\(p.id)") // E2E contract
            if onToggle != nil {
                Image(systemName: "chevron.right").glyphFont(11, weight: .semibold).foregroundStyle(MStyle.chevron)
                    .rotationEffect(.degrees(collapsed ? 0 : 90))
                    .frame(width: 16)
                    .accessibilityHidden(true)
            }
        }
        .padding(.leading, 20).padding(.trailing, 16)
        .contextMenu {
            Button(action: onNewChat) { Label("New chat", systemImage: "square.and.pencil") }
            if let onOpen { Button(action: onOpen) { Label("Show all chats", systemImage: "list.bullet") } }
            if let onToggle { Button(action: onToggle) { Label(collapsed ? "Expand" : "Collapse", systemImage: collapsed ? "chevron.down" : "chevron.up") } }
        }
    }

    /// Needs you > failed > working (finished turns stay quiet on the folder).
    static func attention(_ rows: [MobileListRowData]) -> (label: String, color: Color)? {
        guard let d = MobileThreadAFolders.dot(rows), d.label != "done" else { return nil }
        return d
    }
}

/// Full-width list row on the screen colour, no separator (headers, project rows, show all).
struct MobileChatsListChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .listRowInsets(EdgeInsets())
            .listRowBackground(MStyle.screen)
            .listRowSeparator(.hidden)
    }
}

struct MobileChatsShowAllRow: View {
    let label: String
    let indent: CGFloat
    let onPress: () -> Void

    var body: some View {
        Button(action: onPress) {
            Text(label).textFont(14).foregroundStyle(MStyle.muted)
                .frame(maxWidth: .infinity, minHeight: UIDevice.current.userInterfaceIdiom == .pad ? 44 : 36, alignment: .leading)
                .padding(.leading, indent)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - Default providers

private struct MobileDefaultProvidersKey: EnvironmentKey {
    static let defaultValue: [String: String] = [:]
}

extension EnvironmentValues {
    /// Default provider instance of each project (project id to instance id), for the row marks.
    var mobileDefaultProviders: [String: String] {
        get { self[MobileDefaultProvidersKey.self] }
        set { self[MobileDefaultProvidersKey.self] = newValue }
    }
}

extension FondationStoreViewModel {
    /// Project id to its default provider instance.
    var defaultProvidersByProject: [String: String] {
        Dictionary((shell?.projects ?? []).map { ($0.id, $0.defaultProviderInstanceId) }, uniquingKeysWith: { a, _ in a })
    }
}
