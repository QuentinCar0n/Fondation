import SwiftUI

// [bots] The hero card of a bot's Today tab (Wave 2 of docs/design/2026-12-19-bots-review.md):
// one sentence about the day ("Busier than usual"), one ring of the work done against the day's
// goal (the usual day or today's plan, whichever is larger; a full ring means the goal is reached)
// with the usual day as a faint tick, the count in the centre, then only the facts that carry
// information. When nothing waits, one calm line says so instead of a row of zeros.

/// "Today" at a glance.
public struct BotGlanceCard: View {
    let digest: BotDayDigest
    let showsSpend: Bool
    let queued: Int
    let updatedAt: Int64?
    let caption: String?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(digest: BotDayDigest, showsSpend: Bool, queued: Int = 0, updatedAt: Int64? = nil, caption: String? = nil) {
        self.digest = digest
        self.showsSpend = showsSpend
        self.queued = queued
        self.updatedAt = updatedAt
        self.caption = caption
    }

    public var body: some View {
        DataCard(title: "Today", symbol: "sun.max.fill", hue: .accent,
                 // At accessibility sizes the header has no room for both: the title wins.
                 timestamp: typeSize.isAccessibilitySize ? nil : updatedAt.map { "Updated \(BotProactiveText.clock($0))" }) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(BotDayText.sentence(digest.pace))
                        .font(DataType.sentence).foregroundStyle(DataSurface.primary(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                    if let caption {
                        Text(caption).font(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                    : AnyLayout(HStackLayout(alignment: .center, spacing: 20))
                layout {
                    ring
                    facts.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    // MARK: Ring

    private var diameter: CGFloat { typeSize.isAccessibilitySize ? 148 : 120 }

    private var rings: [RingValue] {
        var r = [RingValue(label: "Done", value: Double(digest.doneCount), goal: digest.goal, hue: .green)]
        if showsSpend, let spend = digest.spendUsd, let cap = digest.limitUsd, cap > 0 {
            r.append(RingValue(label: "Spend", value: spend, goal: cap, hue: .blue))
        }
        return r
    }

    private var ring: some View {
        RingGauge(rings, diameter: diameter) {
            VStack(spacing: 0) {
                Text("\(digest.doneCount)")
                    .font(.system(.largeTitle, design: .rounded, weight: .bold).monospacedDigit())
                    .foregroundStyle(DataSurface.primary(scheme))
                    .contentTransition(.numericText())
                    .minimumScaleFactor(0.5).lineLimit(1)
                Text("done").font(.system(.caption, design: .rounded, weight: .semibold))
                    .foregroundStyle(DataSurface.secondary(scheme))
            }
            // The centre has a fixed room inside the ring: cap its type so it never runs over the stroke.
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .overlay { usualTick }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ringLabel)
    }

    /// The usual day as a faint tick across the outer ring, when it sits inside the goal.
    @ViewBuilder private var usualTick: some View {
        if let usual = digest.usual, usual > 0, usual < digest.goal {
            let stroke = RingMath.layout(diameter: diameter, count: rings.count).stroke
            BotRingTick(fraction: usual / digest.goal, stroke: stroke, color: DataSurface.primary(scheme).opacity(0.45))
                .frame(width: diameter, height: diameter)
                .allowsHitTesting(false)
        }
    }

    private var ringLabel: String {
        var s = "\(digest.doneCount) done today"
        if let usual = digest.usual { s += ", usual day \(BotDayText.usualText(usual))" }
        if digest.goalShare >= 1 && digest.doneCount > 0 { s += ", goal reached" }
        if showsSpend, let spend = digest.spendUsd, let cap = digest.limitUsd {
            s += String(format: ", spent %.2f dollars of %.2f", spend, cap)
        }
        return s
    }

    // MARK: Facts

    private struct Fact: Identifiable {
        enum Tone { case plain, needsYou, live }
        let id: String
        let symbol: String
        let hue: DataHue
        let value: String
        let label: String
        var tone: Tone = .plain
    }

    private var factList: [Fact] {
        var f: [Fact] = []
        if digest.waitingCount > 0 {
            f.append(Fact(id: "needs", symbol: "hand.raised.fill", hue: .graphite, value: "\(digest.waitingCount)",
                          label: digest.waitingCount == 1 ? "needs you" : "need you", tone: .needsYou))
        }
        if digest.running {
            f.append(Fact(id: "now", symbol: "bolt.fill", hue: .orange, value: "Working", label: "now", tone: .live))
        }
        if let usual = digest.usual {
            f.append(Fact(id: "usual", symbol: "chart.bar.fill", hue: .graphite, value: BotDayText.usualText(usual), label: "on a usual day"))
        } else if digest.plannedToday > 0 {
            f.append(Fact(id: "planned", symbol: "calendar", hue: .graphite, value: "\(digest.plannedToday)", label: "more planned today"))
        }
        if let next = digest.nextRunAt {
            f.append(Fact(id: "next", symbol: "clock.fill", hue: .graphite, value: BotDayDigest.when(next).capitalizedFirst,
                          label: digest.nextRunTitle?.lowercased() ?? "next run"))
        }
        if showsSpend, let spend = digest.spendUsd, spend > 0 {
            f.append(Fact(id: "spend", symbol: "dollarsign.circle.fill", hue: .blue, value: BotDayDigest.usd(spend),
                          label: digest.limitUsd.map { String(format: "of %.2f $ today", $0) } ?? "today"))
        }
        if !showsSpend, queued > 0 {
            f.append(Fact(id: "queue", symbol: "tray.full.fill", hue: .graphite, value: "\(queued)", label: "in the queue"))
        }
        return Array(f.prefix(4))
    }

    @ViewBuilder private var facts: some View {
        let list = factList
        let calm = digest.waitingCount == 0 && !digest.running && queued == 0
        VStack(alignment: .leading, spacing: 10) {
            ForEach(list) { fact in factRow(fact) }
            if calm {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").font(.system(.subheadline, weight: .semibold))
                        .foregroundStyle(DataHue.mint.ink(scheme))
                        .accessibilityHidden(true)
                    Text(list.isEmpty ? "Nothing waiting, nothing planned" : "Nothing waiting")
                        .font(.system(.subheadline, weight: .medium)).foregroundStyle(DataSurface.secondary(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func factRow(_ f: Fact) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: f.symbol).font(.system(.footnote, weight: .semibold))
                .foregroundStyle(f.tone == .needsYou ? BotStyle.amber : f.hue.ink(scheme))
                .frame(minWidth: 18) // grows with the text size: a fixed width let it run into the value
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(f.value)
                    .font(DataType.smallNumber)
                    .foregroundStyle(f.tone == .needsYou ? BotStyle.amber : DataSurface.primary(scheme))
                    .contentTransition(.numericText())
                    .lineLimit(1).minimumScaleFactor(0.7)
                Text(f.label).font(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A short radial tick across a ring at `fraction` of a turn, clockwise from the top.
struct BotRingTick: View {
    let fraction: Double
    let stroke: CGFloat
    let color: Color

    var body: some View {
        BotRingTickShape(fraction: fraction, stroke: stroke)
            .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            .accessibilityHidden(true)
    }
}

/// The tick's line: from just inside the outer ring's stroke to just outside it.
struct BotRingTickShape: Shape {
    let fraction: Double
    let stroke: CGFloat

    func path(in rect: CGRect) -> Path {
        let r = min(rect.width, rect.height) / 2
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let a = (fraction * 360 - 90) * .pi / 180
        let mid = r - stroke / 2
        let inner = mid - stroke / 2 - 2, outer = mid + stroke / 2 + 2
        var p = Path()
        p.move(to: CGPoint(x: c.x + CGFloat(cos(a)) * inner, y: c.y + CGFloat(sin(a)) * inner))
        p.addLine(to: CGPoint(x: c.x + CGFloat(cos(a)) * outer, y: c.y + CGFloat(sin(a)) * outer))
        return p
    }
}
