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

/// iPhone, then this Mac: the two steps that bring Apple Health data here, with the link between
/// them. Used by the empty Home and by "How sync works" on the opt-in screen.
struct HealthSyncFlow: View {
    let platform: HealthPlatform
    var still = false
    /// Shows "Waiting for the first sync" under the second step.
    var waiting = false
    @Environment(\.colorScheme) private var scheme

    private var steps: [(symbol: String, title: String, text: String)] {
        platform == .mac
            ? [("iphone", "On your iPhone", "Open Fondation, go to Health and connect Apple Health. Then tap Sync now."),
               ("macbook", "On this Mac", "Daily summaries arrive here over Fondation Connect, with charts and trends.")]
            : [("iphone", "On this iPhone", "Connect Apple Health. Only daily totals and averages are computed here."),
               ("macbook", "On your Mac", "Summaries go to your own Mac over Fondation Connect. Nothing goes to any cloud.")]
    }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ForEach(Array(steps.enumerated()), id: \.offset) { i, s in
                step(i + 1, s.symbol, s.title, s.text, last: i == steps.count - 1)
                    .frame(maxWidth: .infinity)
            }
        }
        .overlay(alignment: .top) {
            // Link between the two devices, at the height of their icons.
            GeometryReader { g in
                let quarter = g.size.width / 4
                HealthSyncLink(still: still)
                    .frame(width: max(0, quarter * 2 - 72), height: 24)
                    .position(x: g.size.width / 2, y: 28)
            }
            .frame(height: 56)
        }
        .accessibilityElement(children: .combine)
    }

    private func step(_ n: Int, _ symbol: String, _ title: String, _ text: String, last: Bool) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(T3.textStrong(scheme))
                .frame(width: 56, height: 56)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(T3.pill(scheme)))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
                .overlay(alignment: .topTrailing) {
                    Text("\(n)")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                        .foregroundStyle(T3.onAccent(scheme))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(T3.accent(scheme)))
                        .overlay(Circle().strokeBorder(T3.cardBg(scheme), lineWidth: 2))
                        .offset(x: 6, y: -6)
                }
            VStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(T3.textStrong(scheme))
                Text(text)
                    .font(.system(size: 12))
                    .foregroundStyle(T3.textMuted(scheme))
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if waiting && last {
                HealthWaitingBadge(still: still)
            }
        }
        .frame(maxWidth: 260)
    }
}

/// A dashed line with small dots travelling from the iPhone to the Mac, and a lock in the middle.
struct HealthSyncLink: View {
    var still = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: still || reduceMotion)) { ctx in
            let phase = (still || reduceMotion) ? 0.35 : ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.4) / 2.4
            Canvas { gc, size in
                let y = size.height / 2
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y))
                line.addLine(to: CGPoint(x: size.width, y: y))
                gc.stroke(line, with: .color(T3.textDim(scheme).opacity(0.6)), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [2, 5]))
                let accent = T3.accent(scheme)
                for k in 0..<3 {
                    let t = (phase + Double(k) / 3).truncatingRemainder(dividingBy: 1)
                    let x = size.width * t
                    // Fade in at the start and out at the end.
                    let alpha = min(1, min(t, 1 - t) * 6)
                    gc.fill(Path(ellipseIn: CGRect(x: x - 3, y: y - 3, width: 6, height: 6)), with: .color(accent.opacity(alpha)))
                }
            }
        }
        .overlay {
            Image(systemName: "lock.fill")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(T3.textMuted(scheme))
                .frame(width: 22, height: 22)
                .background(Circle().fill(T3.cardBg(scheme)))
                .overlay(Circle().strokeBorder(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
        }
        .accessibilityHidden(true)
    }
}

/// "Waiting for the first sync", with a softly pulsing dot.
struct HealthWaitingBadge: View {
    var still = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: still || reduceMotion)) { ctx in
                let t = (still || reduceMotion) ? 0.5 : (sin(ctx.date.timeIntervalSinceReferenceDate * 2.4) + 1) / 2
                Circle()
                    .fill(T3.accent(scheme))
                    .frame(width: 6, height: 6)
                    .background(Circle().fill(T3.accent(scheme).opacity(0.25 * (1 - t))).frame(width: 6 + 8 * t, height: 6 + 8 * t))
                    .frame(width: 14, height: 14)
            }
            Text("Waiting for the first sync")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(T3.textMuted(scheme))
        }
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(Capsule().fill(T3.pill(scheme).opacity(0.7)))
    }
}

/// Home before the first sync: what to do, in two steps.
struct HealthEmptyData: View {
    let platform: HealthPlatform
    let model: HealthModel
    var still = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 8) {
                Text("No health data yet")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(T3.textStrong(scheme))
                Text(platform == .mac
                     ? "Health data comes from Apple Health on your iPhone. Two steps and it shows up here."
                     : "Sync your Apple Health summaries to your Mac. Only daily totals and averages are sent.")
                    .font(.system(size: 13))
                    .foregroundStyle(T3.textMuted(scheme))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HealthSyncFlow(platform: platform, still: still, waiting: platform == .mac)
                .frame(maxWidth: 560)
            if model.phoneSync != nil {
                Button { Task { await model.syncNow() } } label: {
                    HStack(spacing: 8) {
                        if model.syncing { ProgressView().controlSize(.small) }
                        Text(model.syncing ? "Syncing…" : "Sync now").font(.system(size: 14, weight: .semibold))
                    }
                    .padding(.horizontal, 24)
                    .frame(height: 40)
                    .background(Capsule().fill(T3.textStrong(scheme)))
                    .foregroundStyle(T3.canvas(scheme))
                    .contentShape(Capsule())
                }
                .buttonStyle(HealthPressStyle())
                .disabled(model.syncing)
            }
        }
        .padding(.horizontal, platform == .mac ? 32 : 16)
        .padding(.vertical, 32)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(T3.cardBg(scheme))
                .overlay(
                    // A faint warm light from the top, the Health color.
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(LinearGradient(colors: [HealthPalette.slot(8, scheme).opacity(scheme == .dark ? 0.10 : 0.06), .clear],
                                             startPoint: .top, endPoint: .center))
                )
        )
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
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

struct HealthPromptCard: View {
    let prompt: HealthPrompt
    let platform: HealthPlatform
    let asking: Bool
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let color = HealthPalette.slot(prompt.colorSlot, scheme)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    Image(systemName: prompt.symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(color)
                        .frame(width: 32, height: 32)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(color.opacity(scheme == .dark ? 0.18 : 0.12)))
                    Spacer(minLength: 8)
                    if asking {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(hover ? T3.textStrong(scheme) : T3.textDim(scheme))
                            .opacity(platform == .mac ? (hover ? 1 : 0.0) : 1)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(prompt.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(T3.textStrong(scheme))
                        .lineLimit(1)
                    Text(prompt.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(T3.textMuted(scheme))
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(hover ? T3.selectedRow(scheme).opacity(0.5) : T3.cardBg(scheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(hover ? T3.cardBorder(scheme) : T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(HealthPressStyle())
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Starts a chat with your health summary attached")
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
        let color = HealthPalette.color(metric, scheme)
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
                .foregroundStyle(color)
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
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(hover ? T3.selectedRow(scheme).opacity(0.5) : T3.cardBg(scheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(hover ? T3.cardBorder(scheme) : T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(HealthPressStyle())
        .onHover { v in withAnimation(.easeOut(duration: 0.12)) { hover = v } }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(metric.title), \(h.value.map { metric.format($0) } ?? "no data")\(h.changePercent.map { ", \(HealthFormat.percent($0)) against the previous week" } ?? "")")
        .accessibilityHint("Opens the chart")
    }
}
