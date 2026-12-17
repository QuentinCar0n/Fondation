import SwiftUI

// Home tab of the Health page: the sync explainer (empty state), suggestion cards that start a
// chat, and the metric tiles with their 30-day charts.

// MARK: - Headline of a metric

/// What a tile or a row shows for a metric: the latest reading (measures) or the 7-day daily
/// average (totals), the change against the week before, and the last 30 days.
struct HealthHeadline {
    let value: Double?
    let caption: String
    let changePercent: Double?
    let spark: [HealthPoint]

    @MainActor init(_ metric: HealthMetric, model: HealthModel) {
        let all = model.snapshot.days(metric)
        let today = model.today
        let week = HealthMath.compare(all, metric: metric, range: .week, today: today)
        let latest = HealthMath.stats(HealthMath.days(all, metric: metric, from: .distantPast, to: today), metric: metric).latest
        value = metric.kind == .measure ? latest?.value : week.current.average
        caption = metric.kind == .measure ? (latest.map { HealthDates.label($0.date, bucket: .day) } ?? "") : "7-day average"
        changePercent = week.changePercent
        spark = HealthMath.series(all, metric: metric, range: .month, today: today)
    }
}

// MARK: - Sync explainer

/// iPhone, then the Mac: the two steps that bring Apple Health data here, as two plain rows.
/// Used by "How sync works" on the opt-in screen.
struct HealthSyncFlow: View {
    let platform: HealthPlatform
    @Environment(\.colorScheme) private var scheme

    private var steps: [(symbol: String, title: String, text: String)] {
        platform == .mac
            ? [("iphone", "On your iPhone", "Open Fondation, go to Health and connect Apple Health. Then tap Sync now."),
               ("macbook", "On this Mac", "Daily summaries arrive here over Fondation Connect, with charts and trends.")]
            : [("iphone", "On this iPhone", "Connect Apple Health. Only daily totals and averages are computed here."),
               ("macbook", "On your Mac", "Summaries go to your own Mac over Fondation Connect. Nothing goes to any cloud.")]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(steps, id: \.title) { s in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: s.symbol)
                        .font(.system(size: 15))
                        .foregroundStyle(T3.textMuted(scheme))
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
                        Text(s.text).font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Home before the first sync: a quiet block with one action.
struct HealthEmptyData: View {
    let platform: HealthPlatform
    let model: HealthModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "heart.text.square")
                .font(.system(size: 32))
                .foregroundStyle(T3.textMuted(scheme))
                .accessibilityHidden(true)
            VStack(spacing: 4) {
                Text("No health data yet")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(T3.textStrong(scheme))
                Text(platform == .mac
                     ? "Open Fondation on your iPhone, connect Apple Health and tap Sync now."
                     : "Send daily Apple Health summaries to your Mac.")
                    .font(.system(size: 15))
                    .foregroundStyle(T3.textMuted(scheme))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.phoneSync != nil {
                Button { Task { await model.syncNow() } } label: {
                    HStack(spacing: 8) {
                        if model.syncing { ProgressView().controlSize(.small) }
                        Text(model.syncing ? "Syncing…" : "Sync now").font(.system(size: 15, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                }
                .healthGlassButton(prominent: true)
                .controlSize(.large)
                .disabled(model.syncing)
                .padding(.top, 8)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 32)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Suggestions

/// The suggestion cards, in a grid that wraps with the width (no horizontal scrolling).
struct HealthPromptGrid: View {
    let platform: HealthPlatform
    let asking: String?
    let onTap: (HealthPrompt) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HealthHomeHeader(title: "Ask about your health",
                             subtitle: platform == .mac ? "Starts a chat with a summary of the categories you allow" : nil)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: platform == .mac ? 260 : 150), spacing: 12, alignment: .top)],
                      alignment: .leading, spacing: 12) {
                ForEach(HealthPrompt.all) { p in
                    HealthPromptCard(prompt: p, platform: platform, asking: asking == p.title) { onTap(p) }
                        .disabled(asking != nil)
                }
            }
        }
    }
}

struct HealthHomeHeader: View {
    let title: String
    var subtitle: String?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(T3.textStrong(scheme))
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(T3.textMuted(scheme))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .accessibilityAddTraits(.isHeader)
    }
}

/// Suggestion card: its picture fills the card (dark 3D glass art, subject right of centre), a dark
/// gradient from the top left keeps the title and the one-line description legible. The art is dark in
/// both appearances, so the text stays white and the card reads as a lit tile in light mode too.
struct HealthPromptCard: View {
    let prompt: HealthPrompt
    let platform: HealthPlatform
    let asking: Bool
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var height: CGFloat { platform == .mac ? 150 : 172 }
    private static let radius: CGFloat = 18

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        Button(action: action) {
            ZStack(alignment: .topLeading) {
                art
                legibility
                VStack(alignment: .leading, spacing: 4) {
                    Text(prompt.title)
                        .font(.system(size: platform == .mac ? 15 : 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(prompt.detail)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.74))
                        .lineLimit(platform == .mac ? 1 : 2)
                        .multilineTextAlignment(.leading)
                }
                .shadow(color: .black.opacity(0.35), radius: 6, y: 1)
                .padding(.horizontal, 16)
                .padding(.top, 15)
                .padding(.trailing, platform == .mac ? 40 : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
                corner
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .clipShape(shape)
            .overlay(shape.strokeBorder(.white.opacity(hover ? 0.22 : 0.1), lineWidth: 0.5))
            .shadow(color: .black.opacity(scheme == .dark ? 0 : (hover ? 0.22 : 0.14)), radius: hover ? 14 : 9, y: hover ? 6 : 4)
            .contentShape(shape)
        }
        .buttonStyle(HealthPressStyle())
        .onHover { h in withAnimation(.easeOut(duration: 0.18)) { hover = h } }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Starts a chat with your health summary attached")
    }

    /// The picture, cropped from the right so its subject stays in view on narrow cards.
    /// Mac (wide card): fills the card. iPhone (narrow, tall card): a larger 3:2 picture anchored at the
    /// bottom right, so the subject sits under the text block instead of behind it.
    private var art: some View {
        GeometryReader { geo in
            let w = platform == .mac ? max(geo.size.width, geo.size.height * 1.5) : geo.size.width * 1.32
            Image(prompt.art, bundle: .module)
                .resizable()
                .scaledToFill()
                .frame(width: w, height: w / 1.5)
                // Soft top and left edges: no seam where the picture meets the black card.
                .mask {
                    LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.3)],
                                   startPoint: .top, endPoint: .bottom)
                        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.25)],
                                             startPoint: .leading, endPoint: .trailing))
                }
                .scaleEffect(hover && !reduceMotion ? 1.04 : 1, anchor: .bottomTrailing)
                .frame(width: geo.size.width, height: geo.size.height, alignment: platform == .mac ? .trailing : .bottomTrailing)
                .offset(x: platform == .mac ? 0 : geo.size.width * 0.06, y: platform == .mac ? 0 : geo.size.height * 0.08)
        }
        .background(Color.black)
        .clipped()
        .accessibilityHidden(true)
    }

    /// Dark wash under the text: strong at the top left, gone toward the subject.
    private var legibility: some View {
        ZStack {
            LinearGradient(stops: [.init(color: .black.opacity(0.62), location: 0), .init(color: .black.opacity(0.18), location: 0.55),
                                   .init(color: .clear, location: 1)],
                           startPoint: .top, endPoint: .bottom)
            LinearGradient(stops: [.init(color: .black.opacity(0.45), location: 0), .init(color: .clear, location: 0.6)],
                           startPoint: .leading, endPoint: .trailing)
        }
        .allowsHitTesting(false)
    }

    /// Bottom right: spinner while the chat starts, else an arrow in a glassy circle.
    private var corner: some View {
        Group {
            if asking {
                ProgressView().controlSize(.small).tint(.white)
            } else {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(.ultraThinMaterial.opacity(0.9), in: Circle())
                    .environment(\.colorScheme, .dark)
                    .opacity(platform == .mac ? (hover ? 1 : 0) : 0.9)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
    }
}

// MARK: - Metric tiles

/// Every metric with data, as tiles in a grid (Mac). The iPhone keeps the section cards.
struct HealthTrendsGrid: View {
    let model: HealthModel
    let onOpen: (HealthMetric) -> Void

    var body: some View {
        let metrics = HealthMetric.allCases.filter { !model.snapshot.days($0).isEmpty }
        VStack(alignment: .leading, spacing: 12) {
            HealthHomeHeader(title: "Trends", subtitle: "Last 30 days")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
                ForEach(metrics) { m in
                    HealthMetricTile(metric: m, model: model) { onOpen(m) }
                }
            }
        }
    }
}

struct HealthMetricTile: View {
    let metric: HealthMetric
    let model: HealthModel
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let h = HealthHeadline(metric, model: model)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: metric.symbol)
                        .font(.system(size: 11, weight: .semibold))
                    Text(metric.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(h.caption)
                        .font(.system(size: 11))
                        .foregroundStyle(T3.textMuted(scheme))
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(hover ? T3.textMuted(scheme) : T3.textDim(scheme))
                }
                .foregroundStyle(T3.textMuted(scheme))
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        if let v = h.value {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(metric == .sleep ? metric.format(v) : metric.format(v, unit: false))
                                    .font(.system(size: 24, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(T3.textStrong(scheme))
                                    .lineLimit(1)
                                if metric != .sleep {
                                    Text(metric.unit)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(T3.textMuted(scheme))
                                }
                            }
                        } else {
                            Text("No data this week")
                                .font(.system(size: 13))
                                .foregroundStyle(T3.textMuted(scheme))
                        }
                        if let c = h.changePercent {
                            HStack(spacing: 4) {
                                HealthDelta(percent: c)
                                Text("vs last week").foregroundStyle(T3.textDim(scheme))
                            }
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(T3.textMuted(scheme))
                        } else {
                            Text(" ").font(.system(size: 11))
                        }
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 0)
                    HealthSparkChart(metric: metric, points: h.spark)
                        .frame(maxWidth: 128)
                        .frame(height: 48)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(T3.selectedRow(scheme).opacity(hover ? 0.4 : 0)))
            .healthSurface(scheme)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(HealthPressStyle())
        .onHover { v in withAnimation(.easeOut(duration: 0.12)) { hover = v } }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(metric.title), \(h.value.map { metric.format($0) } ?? "no data")\(h.changePercent.map { ", \(HealthFormat.percent($0)) against the previous week" } ?? "")")
        .accessibilityHint("Opens the chart")
    }
}
