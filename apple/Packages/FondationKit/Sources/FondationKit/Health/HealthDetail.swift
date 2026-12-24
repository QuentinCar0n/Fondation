import Charts
import SwiftUI

/// A metric's page: D / W / M / 6M / Y picker, the headline number with its change, the chart,
/// statistics, breakdowns (sleep stages, workout types), "Ask about this", an about text and the
/// numbers behind the chart.
struct HealthMetricDetail: View {
    let model: HealthModel
    let metric: HealthMetric
    let asking: Bool
    let still: HealthStill?
    /// Back link and title row: the Mac and stills. Off when the page is pushed on the iPhone's
    /// navigation stack, whose bar shows the title and the system back button.
    let showsHeader: Bool
    let platform: HealthPlatform
    let onBack: () -> Void
    let onAsk: (HealthRange) -> Void

    @State private var span: HealthDetailRange
    @State private var selection: Date?
    @State private var showTable = false
    @State private var infoNotes = PageInfoNotes()
    @Environment(\.colorScheme) private var scheme

    init(model: HealthModel, metric: HealthMetric, asking: Bool, still: HealthStill? = nil, showsHeader: Bool = true,
         platform: HealthPlatform = .mac, onBack: @escaping () -> Void, onAsk: @escaping (HealthRange) -> Void) {
        self.model = model
        self.metric = metric
        self.asking = asking
        self.still = still
        self.showsHeader = showsHeader
        self.platform = platform
        self.onBack = onBack
        self.onAsk = onAsk
        _span = State(initialValue: still?.day == true ? .day : HealthDetailRange(still?.range ?? .month))
        _selection = State(initialValue: still?.selection)
    }

    private var range: HealthRange { span.range }

    var body: some View {
        let all = model.snapshot.days(metric)
        let today = model.today
        let points = HealthMath.series(all, metric: metric, range: range, today: today)
        let cmp = HealthMath.compare(all, metric: metric, range: range, today: today)
        HealthScroll(still: still != nil) {
            VStack(alignment: .leading, spacing: 16) {
                if showsHeader { header }
                picker
                if span == .day {
                    HealthDayView(model: model, metric: metric)
                } else {
                    headline(cmp)
                    chartCard(points)
                    statsCard(cmp)
                    if metric == .sleep { sleepStages(points) }
                    if metric == .workouts { workoutTypes(all) }
                }
                askButton
                if span != .day { dataCard(points) }
            }
            .padding(.horizontal, platform == .mac ? 28 : 16)
            .padding(.vertical, 16)
            .frame(maxWidth: 880)
            .frame(maxWidth: .infinity)
        }
        .background(DataSurface.page(scheme).ignoresSafeArea())
        .onChange(of: span) { selection = nil }
        .pageInfoNote("", metric.about)
        .pageInfoHost(infoNotes)
        #if os(iOS)
        .toolbar {
            if !showsHeader {
                ToolbarItem(placement: .topBarTrailing) { PageInfoNotesButton(pageTitle: metric.title, notes: infoNotes) }
            }
        }
        #endif
    }

    // MARK: Header and picker

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: onBack) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").textFont(.style(.subheadline, weight: .semibold))
                    Text("Health").textFont(.style(.subheadline, weight: .medium))
                }
                .frame(minHeight: DataMetrics.minTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(DataHue.accent.ink(scheme))
            .keyboardShortcut(.cancelAction)
            HStack(spacing: 12) {
                Image(systemName: metric.symbol)
                    .textFont(.style(.title3, weight: .semibold))
                    .foregroundStyle(metric.hue.ink(scheme))
                    .frame(width: 40, height: 40)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(metric.hue.wash(scheme)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(metric.section.title).textFont(DataType.captionStrong).foregroundStyle(metric.hue.ink(scheme))
                    Text(metric.title).textFont(28, weight: .bold).foregroundStyle(DataSurface.primary(scheme))
                        .accessibilityAddTraits(.isHeader)
                }
                Spacer(minLength: 8)
                PageInfoNotesButton(pageTitle: metric.title, notes: infoNotes)
            }
        }
    }

    private var picker: some View {
        Picker("Range", selection: Binding(get: { span }, set: { r in withAnimation(DataMotion.change) { span = r } })) {
            ForEach(HealthDetailRange.allCases) { r in
                Text(r.rawValue).tag(r).accessibilityLabel(r.spoken)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: platform == .mac ? 400 : .infinity)
    }

    // MARK: Headline

    private func headline(_ cmp: HealthComparison) -> some View {
        let from = HealthMath.start(of: range, today: model.today)
        return VStack(alignment: .leading, spacing: 4) {
            Text(metric.kind == .total ? "Daily average" : "Average")
                .textFont(DataType.captionStrong)
                .foregroundStyle(DataSurface.secondary(scheme))
            if let avg = cmp.current.average {
                DataCountingValue(avg, format: metric.parts, numberFont: DataType.hero, unitFont: .style(.title3, weight: .semibold, design: .rounded))
                    .id(span)
            } else {
                Text("No data in this range").textFont(.style(.title3, weight: .semibold)).foregroundStyle(DataSurface.secondary(scheme))
            }
            HStack(spacing: 8) {
                Text(HealthDates.span(from, model.today)).textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                if let avg = cmp.current.average, let prev = cmp.previous.average {
                    DataDeltaLabel(DataDelta(current: avg, usual: prev, higherIsBetter: metric.higherIsBetter),
                                   label: "vs \(range.previousLabel)")
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Chart

    private func chartCard(_ points: [HealthPoint]) -> some View {
        DataCard {
            if points.isEmpty {
                DataEmptyState(symbol: "chart.bar.xaxis", hue: metric.hue, title: "No \(metric.title.lowercased()) in this range",
                               message: "Try a longer range, or sync from your iPhone.")
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    chart(points)
                        .frame(height: platform == .mac ? 300 : 260)
                        .padding(.top, metric == .sleep ? 4 : 30) // room for the scrub callout (sleep: its legend)
                    if points.count < 3 {
                        Text("Only \(points.count) \(points.count == 1 ? "reading" : "readings") in this range.")
                            .textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                    }
                }
            }
        }
    }

    @ViewBuilder private func chart(_ points: [HealthPoint]) -> some View {
        if metric == .sleep {
            HealthDetailChart(metric: metric, points: points, range: range, selection: $selection)
        } else {
            TrendChart(points.map { TrendPoint(date: $0.date, value: $0.value, low: $0.low, high: $0.high) },
                       style: metric.trendStyle, hue: metric.hue, title: metric.title,
                       bucket: HealthDetailChart.unit(range), zeroBased: metric.zeroBased,
                       showsAverage: true, goal: range.bucket == .day ? metric.goal : nil,
                       xAxis: HealthDetailChart.ticks(range), xFormat: HealthDetailChart.format(range),
                       valueText: { metric.format($0) },
                       dateText: { HealthDates.label($0, bucket: range.bucket) },
                       selection: $selection)
        }
    }

    // MARK: Statistics

    private func statsCard(_ cmp: HealthComparison) -> some View {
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
        return DataCard(title: "Statistics", symbol: "list.bullet.rectangle", hue: metric.hue) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 136), spacing: 8)], spacing: 8) {
                ForEach(items, id: \.0) { k, v in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(k).textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                        Text(v).textFont(DataType.smallNumber).foregroundStyle(DataSurface.primary(scheme))
                            .lineLimit(1).minimumScaleFactor(0.75)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .dataInsetSurface(scheme)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func sleepStages(_ points: [HealthPoint]) -> some View {
        let n = Double(max(points.count, 1))
        let avg = HealthPalette.stages.map { st in (st, points.reduce(0) { $0 + ($1.parts[st.key] ?? 0) } / n) }
        return DataCard(title: "Average night by stage", symbol: "moon.zzz.fill", hue: .purple) {
            HealthStageBreakdown(stages: avg.map { ($0.0.title, $0.0.hue, $0.1) })
        }
    }

    private func workoutTypes(_ all: [HealthDaySummary]) -> some View {
        let days = HealthMath.days(all, metric: .workouts, from: HealthMath.start(of: range, today: model.today), to: model.today)
        var minutes: [String: Double] = [:]
        var sessions: [String: Int] = [:]
        for d in days { for (k, v) in d.parts { minutes[k, default: 0] += v; sessions[k, default: 0] += 1 } }
        let rows = minutes.sorted { $0.value > $1.value }
        let top = rows.first?.value ?? 1
        return DataCard(title: "By activity", symbol: "figure.mixed.cardio", hue: .green) {
            if rows.isEmpty {
                Text("No workouts in this range").textFont(DataType.body).foregroundStyle(DataSurface.secondary(scheme))
            }
            VStack(spacing: 12) {
                ForEach(rows, id: \.key) { k, v in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(k).textFont(.style(.subheadline, weight: .medium)).foregroundStyle(DataSurface.primary(scheme))
                            Spacer()
                            Text("\(sessions[k] ?? 0) sessions").textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                            Text(HealthFormat.number(v) + " min").textFont(DataType.smallNumber).foregroundStyle(DataSurface.primary(scheme))
                                .frame(minWidth: 72, alignment: .trailing)
                        }
                        GeometryReader { geo in
                            Capsule().fill(DataHue.green.track(scheme))
                                .overlay(alignment: .leading) {
                                    Capsule().fill(DataHue.green.mark(scheme)).frame(width: max(6, geo.size.width * v / top))
                                }
                        }
                        .frame(height: 6)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    // MARK: Ask, about, data

    private var askButton: some View {
        VStack(spacing: 6) {
            Button { onAsk(range) } label: {
                HStack(spacing: 8) {
                    if asking { ProgressView().controlSize(.small).tint(FStyle.onAccent(scheme)) } else { Image(systemName: "bubble.left.and.text.bubble.right.fill") }
                    Text("Ask about this")
                }
                .frame(maxWidth: .infinity)
            }
            .healthButton(prominent: true)
            .controlSize(.large)
            .disabled(asking || !model.snapshot.allowed(metric))
            .accessibilityHint("Starts a chat with this summary attached")
            if !model.snapshot.allowed(metric) {
                Text("Allow \(metric.title) in Accounts to ask about it.")
                    .textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
            }
        }
    }

    /// The numbers behind the chart, for reading without the chart.
    private func dataCard(_ points: [HealthPoint]) -> some View {
        DataCard {
            VStack(alignment: .leading, spacing: 0) {
                Button { withAnimation(DataMotion.change) { showTable.toggle() } } label: {
                    HStack {
                        Text(showTable ? "Hide All Data" : "Show All Data").textFont(.style(.subheadline, weight: .semibold))
                            .foregroundStyle(DataHue.accent.ink(scheme))
                        Spacer()
                        Image(systemName: showTable ? "chevron.up" : "chevron.down")
                            .textFont(.style(.footnote, weight: .semibold))
                            .foregroundStyle(DataSurface.tertiary(scheme))
                    }
                    .frame(minHeight: DataMetrics.minTarget - 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showTable {
                    ForEach(points.reversed()) { p in
                        Rectangle().fill(DataSurface.separator(scheme)).frame(height: 0.5)
                        HStack {
                            Text(HealthDates.label(p.date, bucket: range.bucket)).foregroundStyle(DataSurface.primary(scheme))
                            Spacer()
                            Text(metric.format(p.value)).monospacedDigit().foregroundStyle(DataSurface.primary(scheme))
                        }
                        .textFont(.style(.subheadline))
                        .padding(.vertical, 8)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}

/// A proportional bar of parts (sleep stages), then the labelled legend: identity never rests on
/// colour alone.
struct HealthStageBreakdown: View {
    let stages: [(title: String, hue: DataHue, hours: Double)]
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let total = max(stages.reduce(0) { $0 + $1.hours }, 0.01)
        VStack(alignment: .leading, spacing: 12) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(stages, id: \.title) { st in
                        RoundedRectangle(cornerRadius: 3, style: .continuous).fill(st.hue.mark(scheme))
                            .frame(width: max(0, (geo.size.width - CGFloat(stages.count - 1) * 2) * st.hours / total))
                    }
                }
            }
            .frame(height: 14)
            .accessibilityHidden(true)
            ForEach(stages, id: \.title) { st in
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 3).fill(st.hue.mark(scheme)).frame(width: 10, height: 10)
                    Text(st.title).textFont(.style(.subheadline)).foregroundStyle(DataSurface.primary(scheme))
                    Spacer()
                    Text(HealthMetric.sleep.format(st.hours)).textFont(DataType.smallNumber).foregroundStyle(DataSurface.primary(scheme))
                    Text(HealthFormat.number(st.hours / total * 100) + "%").textFont(DataType.caption)
                        .foregroundStyle(DataSurface.secondary(scheme)).frame(minWidth: 40, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}
