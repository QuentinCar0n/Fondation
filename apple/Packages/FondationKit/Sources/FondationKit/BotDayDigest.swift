import Foundation

// [bots] The numbers behind a bot's day, read from its Today feed (docs/design/2026-12-19-bots-review.md):
// the ring (done, running, waiting for you), the activity per hour for the sparkline and the day
// timeline, the next scheduled run, the spend against the daily cap, and the highlight sentences
// ("Did 5 things today", "Waiting for your OK for 12 min"). Pure values, the same on Mac and iOS,
// so both apps draw the same day and the tests pin every sentence.

public struct BotDayDigest: Equatable, Sendable {
    /// One event of the day timeline: something done, or something coming.
    public struct Event: Equatable, Sendable, Identifiable {
        public enum Kind: String, Sendable { case done, proactive, briefing, waiting, check, briefingNext, schedule }
        public let id: String
        public let kind: Kind
        public let at: Int64
        public let title: String
        public let detail: String?
        /// False for an event still to come.
        public var past: Bool { kind == .done || kind == .proactive || kind == .briefing || kind == .waiting }
    }

    public let doneCount: Int
    public let proactiveCount: Int
    public let waitingCount: Int
    public let approvalsWaiting: Int
    public let running: Bool
    public let quietChecks: Int
    /// Things done per local hour, 0 to 23.
    public let hourly: [Int]
    public let events: [Event]
    public let nextRunAt: Int64?
    public let nextRunTitle: String?
    /// Oldest approval still open, in ms since 1970.
    public let oldestWaitAt: Int64?
    public let spendUsd: Double?
    public let limitUsd: Double?
    /// Things done on each of the 7 days before today, oldest first.
    public let history: [Int]
    /// Runs still planned for today (scheduled tasks, briefings, checks before midnight).
    public let plannedToday: Int

    /// The usual day: the mean of the six days before today, the same days the week chart shows
    /// next to today, so "3 on a usual day" and the chart's average agree. Nil until 3 days had work.
    public var usual: Double? { BotDayText.usual(Array(history.suffix(6))) }

    /// What is still to do today: waiting for you, running, planned.
    public var toDo: Int { waitingCount + (running ? 1 : 0) + plannedToday }

    /// The ring's goal: the larger of the usual day and today's plan (done plus still to do).
    /// A full ring means the goal is reached.
    public var goal: Double { max(usual ?? 0, Double(doneCount + toDo), 1) }

    /// Share of the goal done, 0...1.
    public var goalShare: Double { min(Double(doneCount) / goal, 1) }

    public var pace: BotDayText.Pace { BotDayText.pace(done: doneCount, toDo: toDo, usual: usual) }

    /// Ring segments as shares of the whole: done, running, waiting. All zero on an empty day.
    public var ring: (done: Double, running: Double, waiting: Double) {
        let run = running ? 1 : 0
        let total = Double(doneCount + run + waitingCount)
        guard total > 0 else { return (0, 0, 0) }
        return (Double(doneCount) / total, Double(run) / total, Double(waitingCount) / total)
    }

    /// Spend against the cap, 0 to 1 (more than 1 when over), nil without a reading.
    public var budgetShare: Double? {
        guard let spendUsd, let limitUsd, limitUsd > 0 else { return nil }
        return spendUsd / limitUsd
    }

    /// - waitingElsewhere: cards waiting in the bot's home thread that the feed does not list (a
    ///   provider's own approval requests); the larger of the two counts is the "Needs you" count.
    public init(feed: BotTodayFeed?, needsYou: [BotNeedsYouItem], status: BotStatus, cost: BotDayCost? = nil,
                waitingElsewhere: Int = 0, now: Date = Date(), calendar: Calendar = .current) {
        let done = feed?.done ?? []
        doneCount = done.count
        proactiveCount = done.filter(\.isProactive).count
        waitingCount = max(needsYou.count, waitingElsewhere)
        let cards: [BotPendingCard] = needsYou.compactMap { if case .approval(let c) = $0 { c } else { nil } }
        approvalsWaiting = cards.count
        running = status == .working
        quietChecks = feed?.quietChecks.count ?? 0
        var hours = Array(repeating: 0, count: 24)
        for d in done where d.at > 0 {
            let h = calendar.component(.hour, from: Date(timeIntervalSince1970: Double(d.at) / 1000))
            hours[h] += 1
        }
        hourly = hours
        oldestWaitAt = cards.map(\.openedAt).filter { $0 > 0 }.min()
        spendUsd = cost?.usd
        limitUsd = cost.map(\.limitUsd)
        history = feed?.history ?? []

        var ev: [Event] = done.map { d in
            let kind: Event.Kind = d.kind == "briefing" ? .briefing : (d.kind == "proactive" ? .proactive : .done)
            let title = d.kind == "turn" ? BotDayText.title(d.title) : (d.title.isEmpty ? "Turn" : d.title)
            return Event(id: "done:\(d.id)", kind: kind, at: d.at, title: title,
                         detail: BotDayText.source(d.source, kind: d.kind))
        }
        for c in cards where c.openedAt > 0 {
            ev.append(Event(id: "wait:\(c.requestId)", kind: .waiting, at: c.openedAt,
                            title: c.title.isEmpty ? "Waiting for your OK" : c.title, detail: "Waiting for your OK"))
        }
        var upcoming: [(Int64, String, Event.Kind, String)] = []
        if let u = feed?.upcoming {
            if feed?.proactive.enabled == true, let n = u.nextCheckAt { upcoming.append((n, "Next check", .check, "check")) }
            if let m = u.morningBriefingAt { upcoming.append((m, "Morning briefing", .briefingNext, "morning")) }
            if let e = u.eveningBriefingAt { upcoming.append((e, "Evening briefing", .briefingNext, "evening")) }
            for s in u.schedules { if let at = s.nextRunAt { upcoming.append((at, s.title.isEmpty ? "Scheduled task" : s.title, .schedule, "sched:\(s.id)")) } }
        }
        upcoming.sort { $0.0 < $1.0 }
        let midnight = calendar.startOfDay(for: now).addingTimeInterval(86_400).timeIntervalSince1970 * 1000
        let nowMs = now.timeIntervalSince1970 * 1000
        // The proactive check repeats all day: it is not a planned piece of work.
        plannedToday = upcoming.filter { $0.2 != .check && Double($0.0) >= nowMs && Double($0.0) < midnight }.count
        nextRunAt = upcoming.first?.0
        nextRunTitle = upcoming.first?.1
        for u in upcoming.prefix(3) { ev.append(Event(id: "next:\(u.3)", kind: u.2, at: u.0, title: u.1, detail: nil)) }
        events = ev.sorted { $0.at == $1.at ? $0.id < $1.id : $0.at < $1.at }
    }

    /// The local hour with the most done, nil on an empty day.
    public var busiestHour: Int? {
        guard let m = hourly.max(), m > 0 else { return nil }
        return hourly.firstIndex(of: m)
    }

    /// One highlight: what kind of fact it is (for its hue and proof), and the sentence.
    public struct Highlight: Equatable, Sendable, Identifiable {
        public enum Kind: String, Sendable { case waiting, done, quiet, proactive, busiest, budget, calm }
        public let kind: Kind
        public let sentence: String
        public var id: String { kind.rawValue }
    }

    /// Up to three facts about the day, most urgent first.
    public func highlightItems(botName: String, now: Date = Date()) -> [Highlight] {
        var out: [Highlight] = []
        if let oldest = oldestWaitAt {
            let mins = max(1, Int((now.timeIntervalSince1970 - Double(oldest) / 1000) / 60))
            out.append(.init(kind: .waiting, sentence: "Waiting for your OK for \(Self.duration(minutes: mins))"))
        }
        if doneCount > 0 {
            out.append(.init(kind: .done, sentence: doneCount == 1 ? "Did 1 thing today" : "Did \(doneCount) things today"))
        } else if quietChecks > 0 {
            out.append(.init(kind: .quiet, sentence: quietChecks == 1 ? "Checked in once, nothing to report"
                                                                       : "Checked in \(quietChecks) times, nothing to report"))
        }
        if proactiveCount > 0 {
            out.append(.init(kind: .proactive, sentence: proactiveCount == 1 ? "Spoke first once" : "Spoke first \(proactiveCount) times"))
        } else if let h = busiestHour, doneCount >= 3, hourly.filter({ $0 > 0 }).count >= 2 {
            // Only when the work spread over several hours: with one active hour it says nothing new.
            out.append(.init(kind: .busiest, sentence: "Busiest around \(BotProactiveText.hour(h))"))
        }
        if let share = budgetShare, share >= 0.8 {
            out.append(.init(kind: .budget, sentence: share >= 1 ? "Reached today's spend cap"
                                                                 : "Used \(Int((share * 100).rounded()))% of today's spend cap"))
        }
        if out.isEmpty { out.append(.init(kind: .calm, sentence: "\(botName) has a quiet day so far")) }
        return Array(out.prefix(3))
    }

    /// The highlight sentences alone.
    public func highlights(botName: String, now: Date = Date()) -> [String] {
        highlightItems(botName: botName, now: now).map(\.sentence)
    }

    /// "12 min", "1 hr 5 min", "3 hr".
    public static func duration(minutes m: Int) -> String {
        if m < 60 { return "\(m) min" }
        let h = m / 60, r = m % 60
        return r == 0 ? "\(h) hr" : "\(h) hr \(r) min"
    }

    /// "in 12 min", "at 18:00", "now".
    public static func when(_ ms: Int64, now: Date = Date()) -> String {
        let mins = Int(((Double(ms) / 1000 - now.timeIntervalSince1970) / 60).rounded(.up))
        if mins <= 0 { return "now" }
        if mins < 60 { return "in \(mins) min" }
        return "at \(BotProactiveText.clock(ms))"
    }

    /// "1.23 $", or a dash without a reading.
    public static func usd(_ v: Double?) -> String {
        guard let v else { return "–" }
        return String(format: "%.2f $", v)
    }
}
