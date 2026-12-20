import SwiftUI

// [bots] The journal at a glance (docs/design/2026-12-19-bots-review.md): how many actions are loaded,
// how many needed the user's OK, how many went wrong, and the typical time of one action, above the
// calm list of actions. Same card on Mac and iOS.

/// Counts over the loaded journal entries.
public struct BotJournalSummary: Equatable, Sendable {
    public let actions: Int
    /// Actions the user approved, declined or let time out.
    public let asked: Int
    /// Actions that ended in an error, a stop, a locked or busy screen, or the user taking over.
    public let problems: Int
    /// Median duration of one action, in ms; nil without entries.
    public let medianMs: Int64?
    /// Actions per bucket, oldest first, over the span of the entries (up to 16 buckets).
    public let buckets: [Int]

    public init(_ entries: [BotJournalEntry]) {
        actions = entries.count
        asked = entries.filter {
            switch $0.decision { case .approvedOnce, .approvedSession, .denied, .timeout: true; default: false }
        }.count
        problems = entries.filter {
            switch $0.outcome { case .ok, .unknown: false; default: true }
        }.count
        let d = entries.map(\.durationMs).sorted()
        medianMs = d.isEmpty ? nil : d[d.count / 2]
        let times = entries.map(\.createdAt).filter { $0 > 0 }
        if let lo = times.min(), let hi = times.max(), hi > lo {
            let n = 16
            var b = Array(repeating: 0, count: n)
            let span = Double(hi - lo)
            for t in times { b[min(n - 1, Int(Double(t - lo) / span * Double(n)))] += 1 }
            buckets = b
        } else {
            buckets = times.isEmpty ? [] : [times.count]
        }
    }
}

/// The summary card on top of the journal.
public struct BotJournalSummaryCard: View {
    let summary: BotJournalSummary
    let filtered: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(summary: BotJournalSummary, filtered: Bool = false) {
        self.summary = summary
        self.filtered = filtered
    }

    public var body: some View {
        DataCard(title: filtered ? "This turn" : "Recent actions", symbol: "list.bullet.rectangle.fill", hue: .orange,
                 timestamp: summary.medianMs.map { "Typical \(FStyle.duration($0))" }) {
            VStack(alignment: .leading, spacing: 12) {
                let cols = typeSize.isAccessibilitySize ? 1 : 3
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: cols), alignment: .leading, spacing: 12) {
                    BotGlanceStat(label: "Actions", value: "\(summary.actions)")
                    BotGlanceStat(label: "Asked you", value: "\(summary.asked)")
                    BotGlanceStat(label: "Went wrong", value: "\(summary.problems)")
                }
                if summary.buckets.count > 1 {
                    Sparkline(summary.buckets.map(Double.init), style: .bars, hue: .orange).frame(height: 28)
                }
            }
        }
    }
}
