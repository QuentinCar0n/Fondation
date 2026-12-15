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
            } else if let m = detail {
                HealthMetricDetail(model: model, metric: m, asking: asking != nil, still: still, onBack: { detail = nil }, onAsk: { range in
                    ask(title: m.title, prompt: "Look at my \(m.title.lowercased()) over the last \(range.days) days. What stands out, and what should I keep an eye on?", range: range, metric: m)
                })
            } else {
                main
            }
        }
        .background(T3.canvas(scheme))
        .confirmationDialog("Delete health data on this Mac?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete health data", role: .destructive) { Task { await model.deleteData() } }
        } message: {
            Text("Every synced day and the agent read log are removed from this Mac. Apple Health on your iPhone is not changed.")
        }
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
            header
            HealthScroll(still: still != nil) {
                VStack(alignment: .leading, spacing: 18) {
                    HealthTabs(tab: $tab)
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
                .padding(.top, 4)
                .padding(.bottom, 28)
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
                if model.phoneSync != nil {
                    Button { Task { await model.syncNow() } } label: { Label("Sync now", systemImage: "arrow.triangle.2.circlepath") }
                }
                Button { tab = .accounts } label: { Label("Agent access", systemImage: "lock.shield") }
                Divider()
                Button(role: .destructive) { confirmDelete = true } label: { Label("Delete health data", systemImage: "trash") }
                Button { Task { await model.turnOff() } } label: { Label("Turn off Health", systemImage: "power") }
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
        VStack(alignment: .leading, spacing: 18) {
            HealthPromptCarousel(asking: asking, still: still != nil) { p in ask(title: p.title, prompt: p.detail, range: p.range) }
            if !model.snapshot.hasData {
                HealthEmptyData(platform: platform, model: model)
            }
            let sections = HealthSection.allCases.filter { s in s.metrics.contains { !model.snapshot.days($0).isEmpty } }
            let columns = platform == .mac ? [GridItem(.adaptive(minimum: 380), spacing: 16, alignment: .top)] : [GridItem(.flexible())]
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                ForEach(sections) { s in
                    HealthSectionCard(section: s, model: model) { detail = $0 }
                }
            }
            HealthFootnote(snapshot: model.snapshot)
        }
    }
}

// MARK: - Tabs

struct HealthTabs: View {
    @Binding var tab: HealthTab
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 6) {
            ForEach(HealthTab.allCases) { t in
                Button { tab = t } label: {
                    Text(t.rawValue)
                        .font(.system(size: 13, weight: tab == t ? .semibold : .medium))
                        .padding(.horizontal, 13).padding(.vertical, 6)
                        .background(Capsule().fill(tab == t ? T3.textStrong(scheme) : T3.pill(scheme)))
                        .foregroundStyle(tab == t ? T3.canvas(scheme) : T3.text(scheme))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(tab == t ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Prompt cards

struct HealthPromptCarousel: View {
    let asking: String?
    var still = false
    let onTap: (HealthPrompt) -> Void
    @State private var scrolled: String?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack(alignment: .trailing) {
            ScrollViewReader { proxy in
                Group {
                    if still {
                        Color.clear.frame(height: 138).overlay(alignment: .leading) { cards }.clipped()
                    } else {
                        ScrollView(.horizontal) { cards }
                    }
                }
                .scrollIndicators(.never)
                .overlay(alignment: .trailing) {
                    Button {
                        let ids = HealthPrompt.all.map(\.id)
                        let i = (scrolled.flatMap { ids.firstIndex(of: $0) } ?? 0) + 2
                        let next = ids[min(i, ids.count - 1)]
                        scrolled = i >= ids.count - 1 ? nil : next
                        withAnimation(.easeOut(duration: 0.3)) { proxy.scrollTo(i >= ids.count - 1 ? ids.last : next, anchor: .leading) }
                    } label: {
                        Image(systemName: "chevron.right").font(.system(size: 12, weight: .bold))
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(T3.cardBg(scheme)).shadow(color: .black.opacity(0.15), radius: 4, y: 1))
                            .overlay(Circle().stroke(T3.cardBorder(scheme), lineWidth: 0.5))
                            .foregroundStyle(T3.textStrong(scheme))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("More suggestions")
                }
            }
        }
    }

    private var cards: some View {
        HStack(spacing: 10) {
            ForEach(HealthPrompt.all) { p in
                Button { onTap(p) } label: { card(p) }
                    .buttonStyle(.plain)
                    .id(p.id)
                    .disabled(asking != nil)
            }
        }
        .padding(.trailing, 40)
    }

    private func card(_ p: HealthPrompt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                Circle().fill(HealthPalette.slot(p.colorSlot, scheme).opacity(scheme == .dark ? 0.22 : 0.14))
                Image(systemName: p.symbol).font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(HealthPalette.slot(p.colorSlot, scheme))
            }
            .frame(width: 36, height: 36)
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Text(p.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
                if asking == p.title { ProgressView().controlSize(.mini) }
            }
            Text(p.detail).font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme)).lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 210, height: 138, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 16).fill(T3.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
        .accessibilityHint("Starts a chat with your health summary attached")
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
            HStack(spacing: 7) {
                Image(systemName: section.symbol).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(HealthPalette.color(section.metrics.first ?? .steps, scheme))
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
        .padding(.bottom, 6)
        .background(RoundedRectangle(cornerRadius: 18).fill(T3.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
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

struct HealthEmptyData: View {
    let platform: HealthPlatform
    let model: HealthModel
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No health data yet").font(.system(size: 15, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
            Text(platform == .mac
                 ? "Open Fondation on your iPhone, go to Health and tap Sync now. Daily summaries arrive here over Fondation Connect."
                 : "Sync your Apple Health summaries to your Mac. Only daily totals and averages are sent.")
                .font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
            if model.phoneSync != nil {
                Button { Task { await model.syncNow() } } label: { Text(model.syncing ? "Syncing…" : "Sync now").font(.system(size: 13, weight: .semibold)) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.syncing)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18).fill(T3.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
    }
}
