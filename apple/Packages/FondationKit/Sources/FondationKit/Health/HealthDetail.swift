import Charts
import SwiftUI

/// A metric's page: range picker, headline with change, large interactive chart, statistics,
/// a data table, and "Ask about this".
struct HealthMetricDetail: View {
    let model: HealthModel
    let metric: HealthMetric
    let asking: Bool
    let still: HealthStill?
    let onBack: () -> Void
    let onAsk: (HealthRange) -> Void

    @State private var range: HealthRange
    @State private var selection: Date?

    init(model: HealthModel, metric: HealthMetric, asking: Bool, still: HealthStill? = nil,
         onBack: @escaping () -> Void, onAsk: @escaping (HealthRange) -> Void) {
        self.model = model
        self.metric = metric
        self.asking = asking
        self.still = still
        self.onBack = onBack
        self.onAsk = onAsk
        _range = State(initialValue: still?.range ?? .month)
        _selection = State(initialValue: still?.selection)
    }
    @State private var showTable = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let all = model.snapshot.days(metric)
        let today = model.today
        let points = HealthMath.series(all, metric: metric, range: range, today: today)
        let cmp = HealthMath.compare(all, metric: metric, range: range, today: today)
        HealthScroll(still: still != nil) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    Button(action: onBack) {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold))
                            Text("Health").font(.system(size: 14, weight: .medium))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(T3.textMuted(scheme))
                    .keyboardShortcut(.cancelAction)
                    Spacer()
                }
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 9).fill(HealthPalette.color(metric, scheme).opacity(scheme == .dark ? 0.22 : 0.14))
                        Image(systemName: metric.symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(HealthPalette.color(metric, scheme))
                    }
                    .frame(width: 32, height: 32)
                    Text(metric.title).font(.system(size: 22, weight: .bold)).foregroundStyle(T3.textStrong(scheme))
                    Spacer()
                }
                rangePicker
                headline(cmp)
                chartCard(points)
                statsGrid(cmp)
                if metric == .sleep { sleepStages(points) }
                if metric == .workouts { workoutTypes(all) }
                askButton
                dataTable(points)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: 860)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: range) { selection = nil }
    }

    private var rangePicker: some View {
        HStack(spacing: 2) {
            ForEach(HealthRange.allCases) { r in
                Button { withAnimation(.easeOut(duration: 0.2)) { range = r } } label: {
                    Text(r.rawValue)
                        .font(.system(size: 12.5, weight: range == r ? .semibold : .medium).monospacedDigit())
                        .frame(maxWidth: .infinity).frame(height: 28)
                        .background(RoundedRectangle(cornerRadius: 7).fill(range == r ? T3.cardBg(scheme) : .clear)
                            .shadow(color: .black.opacity(range == r ? 0.12 : 0), radius: 2, y: 1))
                        .foregroundStyle(range == r ? T3.textStrong(scheme) : T3.textMuted(scheme))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(range == r ? .isSelected : [])
                .accessibilityLabel(rangeName(r))
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9).fill(T3.pill(scheme)))
        .frame(maxWidth: 360)
    }

    private func rangeName(_ r: HealthRange) -> String {
        switch r {
        case .week: "One week"
        case .month: "One month"
        case .sixMonths: "Six months"
        case .year: "One year"
        }
    }

    private func headline(_ cmp: HealthComparison) -> some View {
        let from = HealthMath.start(of: range, today: model.today)
        return VStack(alignment: .leading, spacing: 4) {
            Text(metric.kind == .total ? "DAILY AVERAGE" : "AVERAGE")
                .font(.system(size: 11, weight: .semibold)).tracking(0.4)
                .foregroundStyle(T3.textMuted(scheme))
            if let avg = cmp.current.average {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(metric == .sleep ? metric.format(avg) : metric.format(avg, unit: false))
                        .font(.system(size: 34, weight: .semibold).monospacedDigit())
                        .foregroundStyle(T3.textStrong(scheme))
                        .contentTransition(.numericText())
                    if metric != .sleep {
                        Text(metric.unit).font(.system(size: 16, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
                    }
                }
            } else {
                Text("No data in this range").font(.system(size: 20, weight: .semibold)).foregroundStyle(T3.textMuted(scheme))
            }
            HStack(spacing: 6) {
                Text(HealthDates.span(from, model.today))
                if let c = cmp.changePercent, let prev = cmp.previous.average {
                    Text("·")
                    HealthDelta(percent: c)
                    Text("vs \(range.previousLabel) (\(metric.format(prev)))")
                }
            }
            .font(.system(size: 12.5))
            .foregroundStyle(T3.textMuted(scheme))
        }
    }

    private func chartCard(_ points: [HealthPoint]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if points.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "chart.xyaxis.line").font(.system(size: 22)).foregroundStyle(T3.textDim(scheme))
                    Text("No \(metric.title.lowercased()) data in this range").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
                    Text("Try a longer range, or sync from your iPhone.").font(.system(size: 12)).foregroundStyle(T3.textDim(scheme))
                }
                .frame(maxWidth: .infinity, minHeight: 260)
            } else {
                HealthDetailChart(metric: metric, points: points, range: range, selection: $selection)
                    .frame(height: 280)
                    .padding(.top, 34) // room for the value callout
                if points.count < 3 {
                    Text("Only \(points.count) \(points.count == 1 ? "reading" : "readings") in this range.")
                        .font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme))
                }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18).fill(T3.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
    }

    private func statsGrid(_ cmp: HealthComparison) -> some View {
        let s = cmp.current
        var items: [(String, String)] = [
            ("Low", s.low.map { metric.format($0) } ?? "None"),
            ("Average", s.average.map { metric.format($0) } ?? "None"),
            ("High", s.high.map { metric.format($0) } ?? "None"),
        ]
        if metric.kind == .total, let t = s.total, metric != .sleep { items.append(("Total", metric.format(t))) }
        if let goal = metric.goal {
            let met = HealthMath.days(model.snapshot.days(metric), metric: metric, from: HealthMath.start(of: range, today: model.today), to: model.today)
                .filter { $0.value >= goal }.count
            items.append(("Goal met", "\(met) of \(s.daysWithData) days"))
        }
        items.append(("Days with data", "\(s.daysWithData) of \(range.days)"))
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
            ForEach(items, id: \.0) { k, v in
                VStack(alignment: .leading, spacing: 3) {
                    Text(k).font(.system(size: 11.5, weight: .medium)).foregroundStyle(T3.textMuted(scheme))
                    Text(v).font(.system(size: 15, weight: .semibold).monospacedDigit()).foregroundStyle(T3.textStrong(scheme))
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(T3.cardBg(scheme)))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
            }
        }
    }

    private func sleepStages(_ points: [HealthPoint]) -> some View {
        let n = Double(max(points.count, 1))
        let avg = HealthPalette.stages.map { st in (st, points.reduce(0) { $0 + ($1.parts[st.key] ?? 0) } / n) }
        let total = max(avg.reduce(0) { $0 + $1.1 }, 0.01)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Average night by stage").font(.system(size: 14, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
            // One proportional bar, then the labeled legend (identity never rests on color alone).
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(avg, id: \.0.key) { st, v in
                        RoundedRectangle(cornerRadius: 3).fill(HealthPalette.slot(st.slot, scheme))
                            .frame(width: max(0, (geo.size.width - 6) * v / total))
                    }
                }
            }
            .frame(height: 12)
            ForEach(avg, id: \.0.key) { st, v in
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 2).fill(HealthPalette.slot(st.slot, scheme)).frame(width: 10, height: 10)
                    Text(st.title).font(.system(size: 13)).foregroundStyle(T3.text(scheme))
                    Spacer()
                    Text(HealthMetric.sleep.format(v)).font(.system(size: 13).monospacedDigit()).foregroundStyle(T3.textStrong(scheme))
                    Text(HealthFormat.number(v / total * 100) + "%").font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(T3.textMuted(scheme)).frame(width: 40, alignment: .trailing)
                }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18).fill(T3.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
    }

    private func workoutTypes(_ all: [HealthDaySummary]) -> some View {
        let days = HealthMath.days(all, metric: .workouts, from: HealthMath.start(of: range, today: model.today), to: model.today)
        var minutes: [String: Double] = [:]
        var sessions: [String: Int] = [:]
        for d in days { for (k, v) in d.parts { minutes[k, default: 0] += v; sessions[k, default: 0] += 1 } }
        let rows = minutes.sorted { $0.value > $1.value }
        return VStack(alignment: .leading, spacing: 10) {
            Text("By activity").font(.system(size: 14, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
            if rows.isEmpty {
                Text("No workouts in this range").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
            }
            ForEach(rows, id: \.key) { k, v in
                HStack {
                    Text(k).font(.system(size: 13)).foregroundStyle(T3.text(scheme))
                    Spacer()
                    Text("\(sessions[k] ?? 0) sessions").font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                    Text(HealthFormat.number(v) + " min").font(.system(size: 13).monospacedDigit()).foregroundStyle(T3.textStrong(scheme))
                        .frame(width: 80, alignment: .trailing)
                }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18).fill(T3.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(T3.cardBorder(scheme).opacity(0.6), lineWidth: 0.5))
    }

    private var askButton: some View {
        Button { onAsk(range) } label: {
            HStack(spacing: 8) {
                if asking { ProgressView().controlSize(.small) } else { Image(systemName: "bubble.left.and.text.bubble.right.fill") }
                Text("Ask about this").font(.system(size: 14, weight: .semibold))
            }
            .frame(maxWidth: .infinity).frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 12).fill(T3.textStrong(scheme)))
            .foregroundStyle(T3.canvas(scheme))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(asking || !model.snapshot.allowed(metric))
        .overlay(alignment: .bottom) {
            if !model.snapshot.allowed(metric) {
                Text("Allow \(metric.title) in Accounts to ask about it.")
                    .font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme))
                    .offset(y: 20)
            }
        }
        .padding(.bottom, model.snapshot.allowed(metric) ? 0 : 16)
        .accessibilityHint("Starts a chat with this summary attached")
    }

    /// The numbers behind the chart, for reading without the chart.
    private func dataTable(_ points: [HealthPoint]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation { showTable.toggle() } } label: {
                HStack(spacing: 5) {
                    Image(systemName: showTable ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .bold))
                    Text(showTable ? "Hide data" : "Show data").font(.system(size: 12.5, weight: .medium))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(T3.textMuted(scheme))
            if showTable {
                ForEach(points.reversed()) { p in
                    HStack {
                        Text(HealthDates.label(p.date, bucket: range.bucket)).foregroundStyle(T3.text(scheme))
                        Spacer()
                        Text(metric.format(p.value)).monospacedDigit().foregroundStyle(T3.textStrong(scheme))
                    }
                    .font(.system(size: 12.5))
                    .padding(.vertical, 3)
                    Rectangle().fill(T3.divider(scheme)).frame(height: 0.5)
                }
            }
        }
    }
}
