import Charts
import SwiftUI

/// A chat started from Health, as the host lists it on the Chats tab.
public struct HealthChatItem: Identifiable, Sendable {
    public var id: String
    public var title: String
    public var updatedAtMs: Int64
    public init(id: String, title: String, updatedAtMs: Int64) {
        self.id = id
        self.title = title
        self.updatedAtMs = updatedAtMs
    }
}

public enum HealthPlatform: Sendable { case mac, phone }

/// Thread titles of chats started from Health start with this, so the Chats tab can list them.
public let healthChatTitlePrefix = "Health · "

/// A still for design captures (ImageRenderer): the tab or metric to show, no scrolling.
public struct HealthStill: Sendable {
    public var tab: String
    public var metric: HealthMetric?
    public var range: HealthRange
    public var selection: Date?
    /// The detail's D (one day) view instead of `range`.
    public var day: Bool
    public init(tab: String = "Home", metric: HealthMetric? = nil, range: HealthRange = .month, selection: Date? = nil, day: Bool = false) {
        self.tab = tab
        self.metric = metric
        self.range = range
        self.selection = selection
        self.day = day
    }
}

/// A vertical ScrollView, or the plain content for a still (ImageRenderer draws no scroll content).
struct HealthScroll<Content: View>: View {
    let still: Bool
    @ViewBuilder let content: Content
    var body: some View {
        if still { content.frame(maxHeight: .infinity, alignment: .top) } else { ScrollView { content } }
    }
}

enum HealthTab: String, CaseIterable, Identifiable {
    case home = "Home", chats = "Chats", records = "Records", accounts = "Accounts"
    var id: String { rawValue }
}

/// The Health page (Mac main pane, iPad and iPhone), modeled on the Claude app's Health section:
/// Home (prompt cards, metric sections), Chats, Records, Accounts. Off until the user opts in.
public struct HealthPage: View {
    @Bindable var model: HealthModel
    let platform: HealthPlatform
    let chats: [HealthChatItem]
    /// Starts a chat: thread title, then the first message (prompt with the summary attached).
    let onAsk: (String, String) -> Void
    let onOpenChat: (String) -> Void
    let onClose: (() -> Void)?

    @State private var tab: HealthTab
    @State private var detail: HealthMetric?
    private let still: HealthStill?
    @State private var asking: String?
    @State private var confirmDelete = false
    @State private var infoNotes = PageInfoNotes()
    @Environment(\.colorScheme) private var scheme

    /// iPhone and iPad (not a still): system navigation bar, metric pages pushed on the stack.
    private var phoneNav: Bool { platform == .phone && still == nil }

    public init(model: HealthModel, platform: HealthPlatform, chats: [HealthChatItem] = [],
                onAsk: @escaping (String, String) -> Void, onOpenChat: @escaping (String) -> Void = { _ in },
                onClose: (() -> Void)? = nil, still: HealthStill? = nil) {
        self.model = model
        self.still = still
        _tab = State(initialValue: still.flatMap { HealthTab(rawValue: $0.tab) } ?? .home)
        _detail = State(initialValue: still?.metric)
        self.platform = platform
        self.chats = chats
        self.onAsk = onAsk
        self.onOpenChat = onOpenChat
        self.onClose = onClose
    }

    public var body: some View {
        Group {
            if !model.loaded && model.loading {
                VStack(spacing: DataMetrics.gridSpacing) {
                    ForEach(0..<3, id: \.self) { _ in DataCard { DataSkeleton() } }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, platform == .mac ? 28 : 16)
                .padding(.top, 16)
                .frame(maxWidth: DataMetrics.maxContentWidth)
                .frame(maxWidth: .infinity)
            } else if !model.snapshot.enabled {
                HealthOptInView(model: model, platform: platform, still: still != nil)
                    // The Mac shows no header here; the iPhone has the button in its navigation bar.
                    .overlay(alignment: .topTrailing) {
                        if !phoneNav { PageInfoNotesButton(pageTitle: "Health", notes: infoNotes).padding(16) }
                    }
            } else if let m = detail, !phoneNav {
                metricDetail(m, showsHeader: true)
            } else {
                main
            }
        }
        .pageInfoHost(infoNotes)
        .background(DataSurface.page(scheme).ignoresSafeArea())
        .environment(\.dataStill, still != nil)
        .modifier(HealthNavChrome(active: phoneNav, title: "Health",
                                  showsMenu: model.loaded && model.snapshot.enabled, notes: infoNotes) { menuItems })
        .modifier(HealthDetailPush(active: phoneNav, detail: $detail) { m in
            metricDetail(m, showsHeader: false)
        })
        .confirmationDialog("Delete health data on this Mac?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete health data", role: .destructive) { Task { await model.deleteData() } }
        } message: {
            Text("Every synced day and the agent read log are removed from this Mac. Apple Health on your iPhone is not changed.")
        }
    }

    private func metricDetail(_ m: HealthMetric, showsHeader: Bool) -> some View {
        HealthMetricDetail(model: model, metric: m, asking: asking != nil, still: still, showsHeader: showsHeader,
                           platform: platform,
                           onBack: { detail = nil }, onAsk: { range in
            ask(title: m.title, prompt: "Look at my \(m.title.lowercased()) over the last \(range.days) days. What stands out, and what should I keep an eye on?", range: range, metric: m)
        })
    }

    /// Sync now, Agent access, Delete, Turn off: the "..." menu (Mac header, iPhone toolbar).
    @ViewBuilder private var menuItems: some View {
        if model.phoneSync != nil {
            Button { Task { await model.syncNow() } } label: { Label("Sync now", systemImage: "arrow.triangle.2.circlepath") }
        }
        Button { tab = .accounts } label: { Label("Agent access", systemImage: "lock.shield") }
        Divider()
        Button(role: .destructive) { confirmDelete = true } label: { Label("Delete health data", systemImage: "trash") }
        Button { Task { await model.turnOff() } } label: { Label("Turn off Health", systemImage: "power") }
    }

    private func ask(title: String, prompt: String, range: HealthRange, metric: HealthMetric? = nil) {
        guard asking == nil else { return }
        asking = title
        Task {
            defer { asking = nil }
            guard let ctx = await model.context(range: range, metric: metric) else { return }
            onAsk(healthChatTitlePrefix + title, HealthModel.chatMessage(prompt: prompt, context: ctx))
        }
    }

    private var main: some View {
        VStack(spacing: 0) {
            if !phoneNav { header }
            HealthScroll(still: still != nil) {
                VStack(alignment: .leading, spacing: 20) {
                    HealthTabs(tab: $tab, platform: platform)
                    if phoneNav && model.demo {
                        Label("Showing sample data", systemImage: "info.circle")
                            .textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                    }
                    if model.macUnreachable {
                        // Mac away: this iPhone's data and the last synced state, one quiet line.
                        HealthUpdatedNote(updatedAtMs: model.updatedAtMs)
                    } else if let e = model.error {
                        DataErrorState(e) { Task { await model.load(nil) } }
                    }
                    switch tab {
                    case .home: home
                    case .chats: HealthChatsTab(chats: chats, onOpen: onOpenChat, onStart: { tab = .home })
                    case .records: HealthRecordsTab(model: model)
                    case .accounts: HealthAccountsTab(model: model, platform: platform, onDelete: { confirmDelete = true })
                    }
                }
                .padding(.horizontal, platform == .mac ? 28 : 16)
                .padding(.top, phoneNav ? 8 : 4)
                .padding(.bottom, 40)
                .frame(maxWidth: DataMetrics.maxContentWidth)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await model.syncNow(); await model.load(nil) }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if let onClose {
                Button(action: onClose) { Image(systemName: "chevron.left").glyphFont(14, weight: .semibold) }
                    .buttonStyle(.plain).foregroundStyle(DataSurface.secondary(scheme)).accessibilityLabel("Back")
            }
            Text("Health").textFont(platform == .mac ? .scaled(28, weight: .bold) : DataType.pageTitle)
                .foregroundStyle(DataSurface.primary(scheme))
                .accessibilityAddTraits(.isHeader)
            if model.demo {
                Text("Sample data").textFont(.style(.caption, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(DataSurface.inset(scheme)))
                    .foregroundStyle(DataSurface.secondary(scheme))
                    .accessibilityLabel("Showing sample data, not your health data")
            }
            Spacer()
            if model.syncing { ProgressView().controlSize(.small) }
            PageInfoNotesButton(pageTitle: "Health", notes: infoNotes)
            Menu {
                menuItems
            } label: {
                Image(systemName: "ellipsis").glyphFont(15, weight: .semibold)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(DataSurface.card(scheme)))
                    .overlay(Circle().strokeBorder(DataSurface.hairline(scheme), lineWidth: 0.5))
                    .foregroundStyle(DataSurface.primary(scheme))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More")
        }
        .padding(.horizontal, platform == .mac ? 28 : 16)
        .padding(.top, platform == .mac ? 20 : 8)
        .padding(.bottom, 12)
        .frame(maxWidth: DataMetrics.maxContentWidth)
        .frame(maxWidth: .infinity)
    }

    private var home: some View {
        VStack(alignment: .leading, spacing: DataMetrics.sectionSpacing) {
            if model.snapshot.hasData {
                HealthTodayCard(model: model) { detail = $0 }
                HealthHighlights(model: model) { detail = $0 }
                HealthCategoryList(model: model, platform: platform) { detail = $0 }
            } else {
                HealthEmptyData(platform: platform, model: model)
            }
            HealthPromptGrid(platform: platform, asking: asking) { p in ask(title: p.title, prompt: p.detail, range: p.range) }
            HealthFootnote(snapshot: model.snapshot)
        }
    }
}

// MARK: - Tabs

struct HealthTabs: View {
    @Binding var tab: HealthTab
    let platform: HealthPlatform

    var body: some View {
        // Native segmented control: Liquid Glass on iOS 26 and macOS 26.
        Picker("Section", selection: $tab) {
            ForEach(HealthTab.allCases) { t in Text(t.rawValue).tag(t) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: platform == .mac ? 360 : .infinity, alignment: .leading)
    }
}

/// iPhone and iPad: a metric's page is pushed on the navigation stack (system back button and
/// swipe back). Elsewhere the page swaps in place.
struct HealthDetailPush<Destination: View>: ViewModifier {
    let active: Bool
    @Binding var detail: HealthMetric?
    @ViewBuilder let destination: (HealthMetric) -> Destination

    func body(content: Content) -> some View {
        #if os(iOS)
        if active {
            content.navigationDestination(item: $detail) { m in
                destination(m)
                    .navigationTitle(m.title)
                    .navigationBarTitleDisplayMode(.large)
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

struct HealthRowStyle: ButtonStyle {
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(DataSurface.primary(scheme).opacity(configuration.isPressed ? 0.06 : hover ? 0.03 : 0))
            .onHover { hover = $0 }
    }
}

/// A change with an arrow, in text ink: color never says alone whether it went up or down.
struct HealthDelta: View {
    let percent: Double
    var body: some View {
        let up = percent > 0.05, down = percent < -0.05
        HStack(spacing: 2) {
            Image(systemName: up ? "arrow.up.right" : down ? "arrow.down.right" : "arrow.right")
                .glyphFont(9, weight: .bold)
            Text(HealthFormat.percent(percent)).monospacedDigit()
        }
    }
}

struct HealthFootnote: View {
    let snapshot: HealthSnapshot
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.fill").textFont(.style(.caption2))
            Text(snapshot.lastSyncMs > 0
                 ? "From Apple Health\(snapshot.device.map { " on \($0)" } ?? ""), synced \(Date(timeIntervalSince1970: Double(snapshot.lastSyncMs) / 1000).formatted(.relative(presentation: .named))). Stored on this Mac only."
                 : "Stored on your Mac only. Nothing goes to any cloud.")
        }
        .textFont(DataType.caption)
        .foregroundStyle(DataSurface.secondary(scheme))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Updated 10:42 · Syncs with your Mac when it's back": the Mac cannot be reached, the page shows
/// what this iPhone has.
struct HealthUpdatedNote: View {
    let updatedAtMs: Int64?
    @Environment(\.colorScheme) private var scheme

    private var text: String {
        let tail = "Syncs with your Mac when it's back"
        guard let ms = updatedAtMs else { return tail }
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let when = Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .shortened)
        return "Updated \(when) · \(tail)"
    }

    var body: some View {
        Label(text, systemImage: "clock.arrow.circlepath")
            .textFont(DataType.caption)
            .foregroundStyle(DataSurface.secondary(scheme))
            .accessibilityIdentifier("fd.health.updated")
    }
}
