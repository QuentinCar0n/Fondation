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
    public init(tab: String = "Home", metric: HealthMetric? = nil, range: HealthRange = .month, selection: Date? = nil) {
        self.tab = tab
        self.metric = metric
        self.range = range
        self.selection = selection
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
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !model.snapshot.enabled {
                HealthOptInView(model: model, platform: platform, still: still != nil)
            } else if let m = detail, !phoneNav {
                metricDetail(m, showsHeader: true)
            } else {
                main
            }
        }
        .background(T3.canvas(scheme))
        .modifier(HealthNavChrome(active: phoneNav, title: "Health",
                                  showsMenu: model.loaded && model.snapshot.enabled) { menuItems })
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
                VStack(alignment: .leading, spacing: 24) {
                    HealthTabs(tab: $tab, platform: platform)
                    if phoneNav && model.demo {
                        Text("Showing sample data").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                    }
                    if let e = model.error {
                        Label(e, systemImage: "exclamationmark.triangle")
                            .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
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
                .padding(.bottom, 32)
                .frame(maxWidth: 980)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await model.syncNow(); await model.load(nil) }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if let onClose {
                Button(action: onClose) { Image(systemName: "chevron.left").font(.system(size: 14, weight: .semibold)) }
                    .buttonStyle(.plain).foregroundStyle(T3.textMuted(scheme)).accessibilityLabel("Back")
            }
            Text("Health").font(.system(size: platform == .mac ? 22 : 28, weight: .bold)).foregroundStyle(T3.textStrong(scheme))
            if model.demo {
                Text("Sample data").font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Capsule().fill(T3.pill(scheme)))
                    .foregroundStyle(T3.textMuted(scheme))
                    .accessibilityLabel("Showing sample data, not your health data")
            }
            Spacer()
            if model.syncing { ProgressView().controlSize(.small) }
            Menu {
                menuItems
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 15, weight: .semibold))
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(T3.pill(scheme)))
                    .foregroundStyle(T3.textStrong(scheme))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More")
        }
        .padding(.horizontal, platform == .mac ? 28 : 16)
        .padding(.top, platform == .mac ? 18 : 8)
        .padding(.bottom, 10)
        .frame(maxWidth: 980)
        .frame(maxWidth: .infinity)
    }

    private var home: some View {
        VStack(alignment: .leading, spacing: 32) {
            if platform == .mac {
                if model.snapshot.hasData {
                    HealthTrendsGrid(model: model) { detail = $0 }
                } else {
                    HealthEmptyData(platform: platform, model: model)
                }
                HealthPromptGrid(platform: platform, asking: asking) { p in ask(title: p.title, prompt: p.detail, range: p.range) }
            } else {
                if !model.snapshot.hasData {
                    HealthEmptyData(platform: platform, model: model)
                }
                HealthPromptGrid(platform: platform, asking: asking) { p in ask(title: p.title, prompt: p.detail, range: p.range) }
                let sections = HealthSection.allCases.filter { s in s.metrics.contains { !model.snapshot.days($0).isEmpty } }
                VStack(spacing: 16) {
                    ForEach(sections) { s in
                        HealthSectionCard(section: s, model: model) { detail = $0 }
                    }
                }
            }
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

// MARK: - Section cards

struct HealthSectionCard: View {
    let section: HealthSection
    let model: HealthModel
    let onOpen: (HealthMetric) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: section.symbol).font(.system(size: 13, weight: .medium))
                    .foregroundStyle(T3.textMuted(scheme))
                Text(section.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
                Spacer()
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 6)
            let metrics = section.metrics.filter { !model.snapshot.days($0).isEmpty }
            ForEach(Array(metrics.enumerated()), id: \.element) { i, m in
                if i > 0 { Rectangle().fill(T3.divider(scheme)).frame(height: 0.5).padding(.leading, 16) }
                Button { onOpen(m) } label: { HealthMetricRow(metric: m, model: model) }
                    .buttonStyle(HealthRowStyle())
            }
        }
        .padding(.bottom, 8)
        .healthSurface(scheme)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct HealthRowStyle: ButtonStyle {
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(T3.selectedRow(scheme).opacity(configuration.isPressed ? 0.9 : hover ? 0.55 : 0))
            .onHover { hover = $0 }
    }
}

/// Title, latest value or 7-day average, change against the week before, and the last 30 days.
struct HealthMetricRow: View {
    let metric: HealthMetric
    let model: HealthModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let all = model.snapshot.days(metric)
        let today = model.today
        let week = HealthMath.compare(all, metric: metric, range: .week, today: today)
        let spark = HealthMath.series(all, metric: metric, range: .month, today: today)
        // Measures show the latest reading; totals the daily average of the last 7 days.
        let latest = HealthMath.stats(HealthMath.days(all, metric: metric, from: .distantPast, to: today), metric: metric).latest
        let headline = metric.kind == .measure ? latest?.value : week.current.average
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(metric.title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
                if let v = headline {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(metric == .sleep ? metric.format(v) : metric.format(v, unit: false))
                            .font(.system(size: 21, weight: .semibold).monospacedDigit())
                            .foregroundStyle(T3.textStrong(scheme))
                        if metric != .sleep {
                            Text(metric.unit).font(.system(size: 12.5, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
                        }
                    }
                } else {
                    Text("No data this week").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                }
                HStack(spacing: 6) {
                    Text(metric.kind == .measure ? (latest.map { HealthDates.label($0.date, bucket: .day) } ?? "") : "7-day average")
                    if let c = week.changePercent {
                        HealthDelta(percent: c)
                    }
                }
                .font(.system(size: 11.5))
                .foregroundStyle(T3.textMuted(scheme))
            }
            Spacer(minLength: 8)
            HealthSparkChart(metric: metric, points: spark)
                .frame(width: 128, height: 46)
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(T3.textDim(scheme))
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(metric.title), \(headline.map { metric.format($0) } ?? "no data")\(week.changePercent.map { ", \(HealthFormat.percent($0)) against the previous week" } ?? "")")
    }
}

/// A change with an arrow, in text ink: color never says alone whether it went up or down.
struct HealthDelta: View {
    let percent: Double
    var body: some View {
        let up = percent > 0.05, down = percent < -0.05
        HStack(spacing: 2) {
            Image(systemName: up ? "arrow.up.right" : down ? "arrow.down.right" : "arrow.right")
                .font(.system(size: 9, weight: .bold))
            Text(HealthFormat.percent(percent)).monospacedDigit()
        }
    }
}

struct HealthFootnote: View {
    let snapshot: HealthSnapshot
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.fill").font(.system(size: 10))
            Text(snapshot.lastSyncMs > 0
                 ? "From Apple Health\(snapshot.device.map { " on \($0)" } ?? ""), synced \(Date(timeIntervalSince1970: Double(snapshot.lastSyncMs) / 1000).formatted(.relative(presentation: .named))). Stored on this Mac only."
                 : "Stored on your Mac only. Nothing goes to any cloud.")
        }
        .font(.system(size: 11.5))
        .foregroundStyle(T3.textMuted(scheme))
    }
}
