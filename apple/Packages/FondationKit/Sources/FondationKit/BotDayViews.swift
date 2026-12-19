import SwiftUI

// [bots] The data cards of a bot's day, shared by the Mac and iOS Today tabs, the iPad list and the
// iPhone strip (docs/design/2026-12-19-data-visual-language.md, review log
// docs/design/2026-12-19-bots-review.md). Built on DataVisuals: solid cards, one hue per meaning.
// Bots hues: green = work done, orange = activity per hour, teal = the bot spoke first, purple =
// quiet checks, blue = spend, graphite = what comes next. Amber stays the "Needs you" status only
// (a word and a dot, never a chart mark).

/// "Today" at a glance: a ring of what got done (and the spend against the cap for a native bot),
/// then four facts: needs you, now, next run, spend or queue.
public struct BotGlanceCard: View {
    let digest: BotDayDigest
    let showsSpend: Bool
    let queued: Int
    let updatedAt: Int64?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(digest: BotDayDigest, showsSpend: Bool, queued: Int = 0, updatedAt: Int64? = nil) {
        self.digest = digest
        self.showsSpend = showsSpend
        self.queued = queued
        self.updatedAt = updatedAt
    }

    public var body: some View {
        DataCard(title: "Today", symbol: "sun.max.fill", hue: .accent,
                 // At accessibility sizes the header has no room for both: the title wins.
                 timestamp: typeSize.isAccessibilitySize ? nil : updatedAt.map { "Updated \(BotProactiveText.clock($0))" }) {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                : AnyLayout(HStackLayout(alignment: .center, spacing: 20))
            layout {
                ring
                stats.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var rings: [RingValue] {
        let handled = Double(digest.doneCount)
        let all = Double(digest.doneCount + digest.waitingCount + (digest.running ? 1 : 0))
        var r = [RingValue(label: "Done", value: handled, goal: max(all, 1), hue: .green)]
        if showsSpend, let spend = digest.spendUsd, let cap = digest.limitUsd, cap > 0 {
            r.append(RingValue(label: "Spend", value: spend, goal: cap, hue: .blue))
        }
        return r
    }

    private var ring: some View {
        RingGauge(rings, diameter: typeSize.isAccessibilitySize ? 148 : 116) {
            VStack(spacing: 0) {
                Text("\(digest.doneCount)")
                    .font(.system(.title, design: .rounded, weight: .bold).monospacedDigit())
                    .foregroundStyle(DataSurface.primary(scheme))
                    .contentTransition(.numericText())
                    .minimumScaleFactor(0.6).lineLimit(1)
                Text("done").font(.system(.caption, weight: .semibold))
                    .foregroundStyle(DataSurface.secondary(scheme))
            }
            // The centre has a fixed room inside the ring: cap its type so it never runs over the stroke.
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .accessibilityLabel(ringLabel)
    }

    private var ringLabel: String {
        var s = "\(digest.doneCount) done today"
        if showsSpend, let spend = digest.spendUsd, let cap = digest.limitUsd {
            s += String(format: ", spent %.2f dollars of %.2f", spend, cap)
        }
        return s
    }

    private var stats: some View {
        let grid = typeSize.isAccessibilitySize ? [GridItem(.flexible())] : [GridItem(.flexible()), GridItem(.flexible())]
        return LazyVGrid(columns: grid, alignment: .leading, spacing: 14) {
            BotGlanceStat(label: "Needs you", value: "\(digest.waitingCount)",
                          tone: digest.waitingCount > 0 ? .needsYou : .plain)
            BotGlanceStat(label: "Now", value: digest.running ? "Working" : "Idle", tone: digest.running ? .live : .plain)
            BotGlanceStat(label: "Next run", value: digest.nextRunAt.map { BotDayDigest.when($0) } ?? "None",
                          caption: digest.nextRunAt == nil ? nil : digest.nextRunTitle)
            if showsSpend {
                BotGlanceStat(label: "Spend", value: BotDayDigest.usd(digest.spendUsd),
                              caption: digest.limitUsd.map { String(format: "of %.2f $", $0) })
            } else {
                BotGlanceStat(label: "Queue", value: "\(queued)", caption: queued == 1 ? "task waiting" : "tasks waiting")
            }
        }
    }
}

/// One fact of the glance card: a small label, a rounded number or word, an optional caption.
public struct BotGlanceStat: View {
    public enum Tone: Sendable { case plain, needsYou, live }
    let label: String
    let value: String
    var caption: String?
    var tone: Tone = .plain
    @Environment(\.colorScheme) private var scheme

    public init(label: String, value: String, caption: String? = nil, tone: Tone = .plain) {
        self.label = label
        self.value = value
        self.caption = caption
        self.tone = tone
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                if tone == .needsYou { Circle().fill(BotStyle.amber).frame(width: 6, height: 6) }
                if tone == .live { Circle().fill(DataHue.orange.mark(scheme)).frame(width: 6, height: 6) }
                Text(label).font(DataType.caption).foregroundStyle(DataSurface.secondary(scheme)).lineLimit(1)
            }
            Text(value)
                .font(DataType.smallNumber)
                .foregroundStyle(tone == .needsYou ? BotStyle.amber : DataSurface.primary(scheme))
                .contentTransition(.numericText())
                .lineLimit(1).minimumScaleFactor(0.7)
            if let caption {
                Text(caption).font(.system(.caption2)).foregroundStyle(DataSurface.secondary(scheme)).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The highlights of the day as solid cards. The "waiting" fact is a Needs you banner (amber word),
/// the others are HighlightCards with their proof.
public struct BotHighlights: View {
    let digest: BotDayDigest
    let botName: String
    let columns: Int
    let now: Date

    public init(digest: BotDayDigest, botName: String, columns: Int = 1, now: Date = Date()) {
        self.digest = digest
        self.botName = botName
        self.columns = columns
        self.now = now
    }

    public var body: some View {
        let items = digest.highlightItems(botName: botName, now: now).filter { $0.kind != .waiting }
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: DataMetrics.gridSpacing, alignment: .top), count: max(1, columns)),
                  alignment: .leading, spacing: DataMetrics.gridSpacing) {
            ForEach(items) { h in card(h) }
        }
    }

    @ViewBuilder
    private func card(_ h: BotDayDigest.Highlight) -> some View {
        switch h.kind {
        case .done:
            HighlightCard(title: "Work done", symbol: "checkmark.circle.fill", hue: .green, sentence: h.sentence,
                          visual: .trend(BotDayViewsMath.activeHours(digest.hourly, now: now), .bars))
        case .busiest:
            // Sentence only: the hour-by-hour bars already sit on the "Work done" card next to it.
            HighlightCard(title: "Activity", symbol: "chart.bar.fill", hue: .orange, sentence: h.sentence)
        case .proactive:
            HighlightCard(title: "On its own", symbol: "sparkles", hue: .teal, sentence: h.sentence)
        case .quiet:
            HighlightCard(title: "Quiet checks", symbol: "moon.zzz.fill", hue: .purple, sentence: h.sentence)
        case .budget:
            if let spend = digest.spendUsd, let cap = digest.limitUsd {
                HighlightCard(title: "Spend", symbol: "dollarsign.circle.fill", hue: .blue, sentence: h.sentence,
                              visual: .comparison(HighlightComparison(currentLabel: "Today", current: spend, currentText: BotDayDigest.usd(spend),
                                                                      usualLabel: "Daily cap", usual: cap, usualText: BotDayDigest.usd(cap))))
            }
        case .calm, .waiting:
            HighlightCard(title: "Today", symbol: "leaf.fill", hue: .graphite, sentence: h.sentence)
        }
    }
}

/// "Needs you" banner: the amber word with how long the oldest approval has waited.
public struct BotNeedsYouBanner: View {
    let count: Int
    let sentence: String?
    @Environment(\.colorScheme) private var scheme

    public init(count: Int, sentence: String?) {
        self.count = count
        self.sentence = sentence
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(BotStyle.amber).frame(width: 8, height: 8).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            VStack(alignment: .leading, spacing: 2) {
                Text(count == 1 ? "1 thing needs you" : "\(count) things need you")
                    .font(DataType.sentence).foregroundStyle(BotStyle.amber)
                    .contentTransition(.numericText())
                if let sentence {
                    Text(sentence).font(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Flighty-style timeline of the day: what the bot did (tabular time, a dot on a rail in the
/// event's hue), a "Now" mark, then what comes next. The whole card opens the conversation.
public struct BotDayTimelineCard: View {
    let digest: BotDayDigest
    let now: Date
    let limit: Int
    let action: (() -> Void)?
    @Environment(\.colorScheme) private var scheme

    public init(digest: BotDayDigest, now: Date = Date(), limit: Int = 6, action: (() -> Void)? = nil) {
        self.digest = digest
        self.now = now
        self.limit = limit
        self.action = action
    }

    public var body: some View {
        let past = Array(digest.events.filter(\.past).suffix(limit))
        let next = digest.events.filter { !$0.past }
        let hidden = digest.events.filter(\.past).count - past.count
        DataCard(title: "Timeline", symbol: "clock.fill", hue: .orange,
                 timestamp: hidden > 0 ? "\(hidden) earlier" : nil, content: {
            VStack(alignment: .leading, spacing: 0) {
                if past.isEmpty && next.isEmpty {
                    Text("Nothing yet today.").font(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                } else {
                    ForEach(Array(past.enumerated()), id: \.element.id) { i, e in
                        row(e, first: i == 0, last: false)
                    }
                    nowMark
                    ForEach(Array(next.enumerated()), id: \.element.id) { i, e in
                        row(e, first: false, last: i == next.count - 1)
                    }
                }
            }
        }, action: action)
        .accessibilityHint(action == nil ? "" : "Opens the conversation")
    }

    private func row(_ e: BotDayDigest.Event, first: Bool, last: Bool) -> some View {
        let style = Self.style(e.kind)
        return TimelineRow(time: BotProactiveText.clock(e.at), title: e.title,
                           detail: e.past ? e.detail : BotDayDigest.when(e.at, now: now).capitalizedFirst,
                           hue: style.hue, symbol: style.symbol, isFirst: first, isLast: last) {
            if e.kind == .waiting {
                Text("Needs you").font(.system(.caption2, weight: .semibold)).foregroundStyle(BotStyle.amber)
                    .padding(.horizontal, 7).frame(minHeight: 20)
                    .background(Capsule().fill(BotStyle.amber.opacity(scheme == .dark ? 0.2 : 0.12)))
            }
        }
    }

    private var nowMark: some View {
        HStack(spacing: 8) {
            Text("Now").font(DataType.captionStrong).foregroundStyle(DataHue.accent.ink(scheme))
            Rectangle().fill(DataHue.accent.mark(scheme).opacity(0.6)).frame(height: 1)
            Text(BotProactiveText.clock(Int64(now.timeIntervalSince1970 * 1000)))
                .font(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    static func style(_ k: BotDayDigest.Event.Kind) -> (hue: DataHue, symbol: String) {
        switch k {
        case .done: (.green, "checkmark")
        case .proactive: (.teal, "sparkles")
        case .briefing: (.purple, "sun.horizon.fill")
        case .waiting: (.graphite, "hand.raised.fill")
        case .check: (.graphite, "clock")
        case .briefingNext: (.graphite, "sun.horizon")
        case .schedule: (.graphite, "calendar")
        }
    }
}

/// A bot as a solid card (iPhone strip and iPad list): its face, name, one status word, the
/// activity of the last hours as bars, and what it did today.
public struct BotSummaryCard: View {
    public enum Size: Sendable { case compact, wide }
    let bot: Bot
    let statusText: String
    let needsYou: Bool
    let working: Bool
    let digest: BotDayDigest
    let size: Size
    let detail: String?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    /// At accessibility sizes a narrow card lets the status wrap rather than cut "Needs you".
    private var lines: Int { typeSize.isAccessibilitySize ? 2 : 1 }

    public init(bot: Bot, statusText: String, needsYou: Bool, working: Bool, digest: BotDayDigest,
                size: Size = .wide, detail: String? = nil) {
        self.bot = bot
        self.statusText = statusText
        self.needsYou = needsYou
        self.working = working
        self.digest = digest
        self.size = size
        self.detail = detail
    }

    public var body: some View {
        Group {
            if size == .compact { compact } else { wide }
        }
        .dataCardSurface(scheme)
        .overlay {
            // The bot's own tint, a thin band along the top edge: its colour without tinting the card.
            // Clipped by the card's own shape so the band follows the rounded corners.
            Rectangle()
                .fill(BotTint.of(botId: bot.id).color)
                .frame(height: 3)
                .frame(maxHeight: .infinity, alignment: .top)
                .clipShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var spoken: String {
        var s = "\(bot.name), \(statusText)"
        s += digest.doneCount == 1 ? ", 1 thing done today" : ", \(digest.doneCount) things done today"
        if let detail { s += ", \(detail)" }
        return s
    }

    private var bars: [Double] { BotDayViewsMath.lastHours(digest.hourly, count: 12) }

    private var status: some View {
        HStack(spacing: 5) {
            if needsYou { Circle().fill(BotStyle.amber).frame(width: 6, height: 6) }
            else if working { Circle().fill(DataHue.orange.mark(scheme)).frame(width: 6, height: 6) }
            Text(statusText)
                .font(.system(.footnote, weight: needsYou ? .semibold : .regular))
                .foregroundStyle(needsYou ? BotStyle.amber : DataSurface.secondary(scheme))
                .lineLimit(lines)
                .fixedSize(horizontal: false, vertical: true)
                .botShimmer(working && !needsYou)
        }
    }

    private var doneLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text("\(digest.doneCount)").font(DataType.smallNumber).foregroundStyle(DataSurface.primary(scheme))
            Text("done today").font(.system(.caption, weight: .medium)).foregroundStyle(DataSurface.secondary(scheme))
                .lineLimit(1)
        }
    }

    private var compact: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                BotAvatar(bot: bot, size: 34, needsYou: needsYou, ringGap: DataSurface.card(scheme))
                Spacer(minLength: 4)
                BotActivityBars(values: bars).frame(width: 52, height: 22).padding(.top, 6)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(bot.name).font(.system(.subheadline, weight: .semibold)).foregroundStyle(DataSurface.primary(scheme))
                    .lineLimit(1)
                status
            }
            doneLine
        }
        .padding(12)
        .padding(.top, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var wide: some View {
        HStack(spacing: 14) {
            BotAvatar(bot: bot, size: 44, needsYou: needsYou, ringGap: DataSurface.card(scheme))
            VStack(alignment: .leading, spacing: 3) {
                Text(bot.name).font(.system(.body, weight: .semibold)).foregroundStyle(DataSurface.primary(scheme)).lineLimit(1)
                status
                if let detail {
                    Text(detail).font(.system(.footnote)).foregroundStyle(DataSurface.secondary(scheme)).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 4) {
                BotActivityBars(values: bars).frame(width: 72, height: 26)
                doneLine
            }
            Image(systemName: "chevron.right").font(.system(.footnote, weight: .semibold))
                .foregroundStyle(DataSurface.tertiary(scheme))
        }
        .padding(DataMetrics.cardPadding)
        .padding(.top, 3)
    }
}

/// The last hours as bars. A quiet stretch (no activity at all) draws a flat baseline of
/// tracks rather than a row of full bars, so "nothing yet" never reads as "very busy".
struct BotActivityBars: View {
    let values: [Double]
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if values.contains(where: { $0 > 0 }) {
            Sparkline(values, style: .bars, hue: .orange)
        } else {
            GeometryReader { geo in
                let w = geo.size.width / CGFloat(max(values.count, 1))
                HStack(spacing: 0) {
                    ForEach(values.indices, id: \.self) { _ in
                        Capsule().fill(DataHue.orange.track(scheme))
                            .frame(width: max(1, w * 0.62), height: 2)
                            .frame(width: w, height: geo.size.height, alignment: .bottom)
                    }
                }
            }
            .accessibilityHidden(true)
        }
    }
}

enum BotDayViewsMath {
    /// Hours from the first active hour (at most 12 before now) up to the current hour, at least 8 bars.
    static func activeHours(_ hourly: [Int], now: Date, calendar: Calendar = .current) -> [Double] {
        let h = calendar.component(.hour, from: now)
        let first = hourly.firstIndex { $0 > 0 } ?? h
        let start = max(0, min(first, h - 7, h))
        return hourly[start...max(start, h)].map(Double.init)
    }

    /// The last `count` hours up to now (today only), oldest first.
    static func lastHours(_ hourly: [Int], count: Int, now: Date = Date(), calendar: Calendar = .current) -> [Double] {
        let h = calendar.component(.hour, from: now)
        let start = max(0, h - count + 1)
        var v = hourly[start...h].map(Double.init)
        while v.count < count { v.insert(0, at: 0) }
        return v
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
