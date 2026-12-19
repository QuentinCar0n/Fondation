import Foundation

// Proactive bots (docs/bots/SPEC.md section 13): settings, the Today feed, open loops and
// memory suggestions. Every type decodes leniently: a field a daemon does not send takes its
// default, an unknown enum value keeps its raw text.

public enum BotProactiveSource: String, Codable, CaseIterable, Sendable, Identifiable {
    case mailCalendar = "mail_calendar"
    case channels
    case fondationThreads = "fondation_threads"
    case web

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .mailCalendar: "Mail & Calendar"
        case .channels: "Unanswered messages"
        case .fondationThreads: "Fondation threads"
        case .web: "Web"
        }
    }

    public var detail: String {
        switch self {
        case .mailCalendar: "Reads Apple Mail, Calendar and Reminders on this Mac: mail to answer, events, conflicts."
        case .channels: "iMessage and Telegram messages nobody answered."
        case .fondationThreads: "Threads stuck, waiting for approval, or finished."
        case .web: "News on the topics you care about."
        }
    }

    public var symbol: String {
        switch self {
        case .mailCalendar: "envelope.badge"
        case .channels: "bubble.left.and.bubble.right"
        case .fondationThreads: "rectangle.stack"
        case .web: "globe"
        }
    }
}

/// Can the bots read Mail, the calendars and reminders on this Mac
/// (`GET /api/bots/local-data/status`, SPEC 13.9). Values: `ok`, `full_disk_access` (Mail),
/// `not_determined`, `denied`, `write_only`, `restricted` (Calendars, Reminders), `no_mail`,
/// `unknown` when the helper did not answer.
public struct BotLocalDataStatus: Codable, Equatable, Sendable {
    public var mail: String
    public var calendar: String
    public var reminders: String
    public var helper: String

    public init(mail: String = "unknown", calendar: String = "unknown", reminders: String = "unknown", helper: String = "unavailable") {
        self.mail = mail
        self.calendar = calendar
        self.reminders = reminders
        self.helper = helper
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mail = (try? c.decode(String.self, forKey: .mail)) ?? "unknown"
        calendar = (try? c.decode(String.self, forKey: .calendar)) ?? "unknown"
        reminders = (try? c.decode(String.self, forKey: .reminders)) ?? "unknown"
        helper = (try? c.decode(String.self, forKey: .helper)) ?? "unavailable"
    }

    public var allGranted: Bool { mail == "ok" && calendar == "ok" && reminders == "ok" }
    /// A Calendars or Reminders prompt was never shown: "Allow" can show it.
    public var canAsk: Bool { calendar == "not_determined" || reminders == "not_determined" }
    /// Something was refused in System Settings: only the user can change it there.
    public var needsSystemSettings: Bool {
        mail == "full_disk_access" || ["denied", "write_only", "restricted"].contains(calendar)
            || ["denied", "write_only", "restricted"].contains(reminders)
    }

    /// One line per part: "Mail: allowed", "Calendars: not allowed yet"...
    public var lines: [(label: String, ok: Bool, detail: String)] {
        guard helper == "ok" else {
            return [("Mail & Calendar", false, "The computer helper is not running. Open the Bots page on the Mac to start it.")]
        }
        func access(_ v: String) -> String {
            switch v {
            case "ok": "Allowed"
            case "not_determined": "Not allowed yet"
            case "write_only": "Add-only access: allow full access in System Settings"
            default: "Refused: allow it in System Settings › Privacy & Security"
            }
        }
        let mailDetail: String = switch mail {
        case "ok": "Allowed (every account set up in Mail)"
        case "no_mail": "Apple Mail is not set up on this Mac"
        case "full_disk_access": "Needs Full Disk Access for Fondation Computer Helper"
        default: "Unknown"
        }
        return [("Mail", mail == "ok", mailDetail),
                ("Calendars", calendar == "ok", access(calendar)),
                ("Reminders", reminders == "ok", access(reminders))]
    }
}

public enum BotProactiveDelivery: String, Codable, CaseIterable, Sendable, Identifiable {
    case app, imessage, telegram
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .app: "Fondation app"
        case .imessage: "iMessage"
        case .telegram: "Telegram"
        }
    }
}

public struct BotQuietHours: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var start: String
    public var end: String

    public init(enabled: Bool = true, start: String = "22:00", end: String = "08:00") {
        self.enabled = enabled
        self.start = start
        self.end = end
    }

    enum CodingKeys: String, CodingKey { case enabled, start, end }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        start = (try? c.decodeIfPresent(String.self, forKey: .start)) ?? "22:00"
        end = (try? c.decodeIfPresent(String.self, forKey: .end)) ?? "08:00"
    }

    /// "22:00 – 08:00".
    public var label: String { "\(start) – \(end)" }
}

public struct BotBriefingSlot: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var time: String

    public init(enabled: Bool = false, time: String) {
        self.enabled = enabled
        self.time = time
    }
}

public struct BotBriefings: Codable, Equatable, Sendable {
    public var morning: BotBriefingSlot
    public var evening: BotBriefingSlot

    public init(morning: BotBriefingSlot = .init(time: "08:00"), evening: BotBriefingSlot = .init(time: "18:00")) {
        self.morning = morning
        self.evening = evening
    }

    enum CodingKeys: String, CodingKey { case morning, evening }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        morning = (try? c.decodeIfPresent(BotBriefingSlot.self, forKey: .morning)) ?? .init(time: "08:00")
        evening = (try? c.decodeIfPresent(BotBriefingSlot.self, forKey: .evening)) ?? .init(time: "18:00")
    }
}

/// `GET` and `PUT /api/bots/{id}/proactive`.
public struct BotProactiveSettings: Codable, Equatable, Sendable {
    public static let minMinutes = 5
    public static let maxMinutes = 1440

    public var enabled: Bool
    public var heartbeatMinutes: Int
    public var quietHours: BotQuietHours
    public var sources: [BotProactiveSource]
    public var instructions: String
    public var delivery: BotProactiveDelivery
    public var briefings: BotBriefings

    public init(enabled: Bool = false, heartbeatMinutes: Int = 30, quietHours: BotQuietHours = .init(),
                sources: [BotProactiveSource] = [], instructions: String = "",
                delivery: BotProactiveDelivery = .app, briefings: BotBriefings = .init()) {
        self.enabled = enabled
        self.heartbeatMinutes = heartbeatMinutes
        self.quietHours = quietHours
        self.sources = sources
        self.instructions = instructions
        self.delivery = delivery
        self.briefings = briefings
    }

    enum CodingKeys: String, CodingKey {
        case enabled, heartbeatMinutes, quietHours, sources, instructions, delivery, briefings
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        heartbeatMinutes = (try? c.decodeIfPresent(Int.self, forKey: .heartbeatMinutes)) ?? 30
        quietHours = (try? c.decodeIfPresent(BotQuietHours.self, forKey: .quietHours)) ?? .init()
        let raw = (try? c.decodeIfPresent([String].self, forKey: .sources)) ?? []
        sources = raw.compactMap(BotProactiveSource.init(rawValue:))
        instructions = (try? c.decodeIfPresent(String.self, forKey: .instructions)) ?? ""
        delivery = (try? c.decodeIfPresent(String.self, forKey: .delivery)).flatMap(BotProactiveDelivery.init(rawValue:)) ?? .app
        briefings = (try? c.decodeIfPresent(BotBriefings.self, forKey: .briefings)) ?? .init()
    }

    /// The settings a New bot template gets on the daemon (SPEC 13.1); nil leaves proactive off.
    public static func template(_ t: BotTemplate) -> BotProactiveSettings? {
        switch t {
        case .assistant:
            var s = BotProactiveSettings(enabled: true, sources: [.mailCalendar, .channels])
            s.briefings.morning.enabled = true
            return s
        case .opsNight:
            // A night bot works while the user sleeps: no quiet hours.
            return BotProactiveSettings(enabled: true, heartbeatMinutes: 15, quietHours: .init(enabled: false),
                                        sources: [.fondationThreads])
        default:
            return nil
        }
    }
}

public enum BotLoopStatus: String, Codable, Sendable {
    case open, done, snoozed
}

public struct BotLoop: Codable, Equatable, Sendable, Identifiable, Hashable {
    public let id: String
    public var title: String
    public var dueAt: Int64?
    public var status: BotLoopStatus
    public var snoozedUntil: Int64?
    public var sourceRef: String?
    public var createdAt: Int64
    public var doneAt: Int64?

    public init(id: String, title: String, dueAt: Int64? = nil, status: BotLoopStatus = .open,
                snoozedUntil: Int64? = nil, sourceRef: String? = nil, createdAt: Int64 = 0, doneAt: Int64? = nil) {
        self.id = id
        self.title = title
        self.dueAt = dueAt
        self.status = status
        self.snoozedUntil = snoozedUntil
        self.sourceRef = sourceRef
        self.createdAt = createdAt
        self.doneAt = doneAt
    }

    enum CodingKeys: String, CodingKey { case id, title, dueAt, status, snoozedUntil, sourceRef, createdAt, doneAt }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        dueAt = try? c.decodeIfPresent(Int64.self, forKey: .dueAt)
        status = (try? c.decodeIfPresent(BotLoopStatus.self, forKey: .status)) ?? .open
        snoozedUntil = try? c.decodeIfPresent(Int64.self, forKey: .snoozedUntil)
        sourceRef = try? c.decodeIfPresent(String.self, forKey: .sourceRef)
        createdAt = (try? c.decodeIfPresent(Int64.self, forKey: .createdAt)) ?? 0
        doneAt = try? c.decodeIfPresent(Int64.self, forKey: .doneAt)
    }

    /// When the loop asks for attention again: the end of its snooze, else its due time.
    public var attentionAt: Int64? { status == .snoozed ? snoozedUntil : dueAt }
}

public struct BotMemorySuggestion: Codable, Equatable, Sendable, Identifiable, Hashable {
    public let id: String
    public var text: String
    public var reason: String
    public var createdAt: Int64

    public init(id: String, text: String, reason: String = "", createdAt: Int64 = 0) {
        self.id = id
        self.text = text
        self.reason = reason
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey { case id, text, reason, createdAt }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        reason = (try? c.decodeIfPresent(String.self, forKey: .reason)) ?? ""
        createdAt = (try? c.decodeIfPresent(Int64.self, forKey: .createdAt)) ?? 0
    }
}

/// An approval card of the bot that waits for the user.
public struct BotPendingCard: Codable, Equatable, Sendable, Hashable {
    public let requestId: String
    public let threadId: String
    public var title: String
    public var detail: String
    public var openedAt: Int64

    public init(requestId: String, threadId: String, title: String, detail: String = "", openedAt: Int64 = 0) {
        self.requestId = requestId
        self.threadId = threadId
        self.title = title
        self.detail = detail
        self.openedAt = openedAt
    }
}

/// One card of "Needs you".
public enum BotNeedsYouItem: Equatable, Sendable, Identifiable, Hashable {
    case approval(BotPendingCard)
    case memory(BotMemorySuggestion)
    case loop(BotLoop)

    public var id: String {
        switch self {
        case .approval(let c): "approval:\(c.requestId)"
        case .memory(let s): "memory:\(s.id)"
        case .loop(let l): "loop:\(l.id)"
        }
    }
}

extension BotNeedsYouItem: Decodable {
    enum KindKey: String, CodingKey { case kind }

    public init(from decoder: Decoder) throws {
        let kind = try decoder.container(keyedBy: KindKey.self).decode(String.self, forKey: .kind)
        switch kind {
        case "approval": self = .approval(try BotPendingCard(from: decoder))
        case "memory": self = .memory(try BotMemorySuggestion(from: decoder))
        case "loop": self = .loop(try BotLoop(from: decoder))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: try decoder.container(keyedBy: KindKey.self),
                                                        debugDescription: "unknown kind \(kind)")
        }
    }
}

public struct BotDoneItem: Decodable, Equatable, Sendable, Identifiable, Hashable {
    public let id: String
    /// `proactive`, `briefing` or `turn`.
    public var kind: String
    public var at: Int64
    public var title: String
    public var text: String?
    public var inboxId: String
    public var deliveredVia: BotProactiveDelivery?
    public var source: String?

    public init(id: String, kind: String, at: Int64, title: String, text: String? = nil, inboxId: String = "",
                deliveredVia: BotProactiveDelivery? = nil, source: String? = nil) {
        self.id = id
        self.kind = kind
        self.at = at
        self.title = title
        self.text = text
        self.inboxId = inboxId
        self.deliveredVia = deliveredVia
        self.source = source
    }

    enum CodingKeys: String, CodingKey { case id, kind, at, title, text, inboxId, deliveredVia, source }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = (try? c.decodeIfPresent(String.self, forKey: .kind)) ?? "turn"
        at = (try? c.decodeIfPresent(Int64.self, forKey: .at)) ?? 0
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        text = try? c.decodeIfPresent(String.self, forKey: .text)
        inboxId = (try? c.decodeIfPresent(String.self, forKey: .inboxId)) ?? ""
        deliveredVia = (try? c.decodeIfPresent(String.self, forKey: .deliveredVia)).flatMap(BotProactiveDelivery.init(rawValue:))
        source = try? c.decodeIfPresent(String.self, forKey: .source)
    }

    /// The bot spoke first (heartbeat message or briefing).
    public var isProactive: Bool { kind == "proactive" || kind == "briefing" }
}

public struct BotUpcomingSchedule: Decodable, Equatable, Sendable, Identifiable, Hashable {
    public let id: String
    public var title: String
    public var nextRunAt: Int64?
}

public struct BotTodayFeed: Decodable, Equatable, Sendable {
    public struct Proactive: Decodable, Equatable, Sendable {
        public var enabled: Bool
        public var heartbeatMinutes: Int
        public var quietNow: Bool
        public var nextCheckAt: Int64?

        public init(enabled: Bool = false, heartbeatMinutes: Int = 30, quietNow: Bool = false, nextCheckAt: Int64? = nil) {
            self.enabled = enabled
            self.heartbeatMinutes = heartbeatMinutes
            self.quietNow = quietNow
            self.nextCheckAt = nextCheckAt
        }
    }

    public struct QuietChecks: Decodable, Equatable, Sendable {
        public var count: Int
        public var since: Int64?
        public init(count: Int = 0, since: Int64? = nil) {
            self.count = count
            self.since = since
        }
    }

    public struct Upcoming: Decodable, Equatable, Sendable {
        public var nextCheckAt: Int64?
        public var morningBriefingAt: Int64?
        public var eveningBriefingAt: Int64?
        public var quietHours: BotQuietHours?
        public var schedules: [BotUpcomingSchedule]
        public var loops: [BotLoop]

        public init(nextCheckAt: Int64? = nil, morningBriefingAt: Int64? = nil, eveningBriefingAt: Int64? = nil,
                    quietHours: BotQuietHours? = nil, schedules: [BotUpcomingSchedule] = [], loops: [BotLoop] = []) {
            self.nextCheckAt = nextCheckAt
            self.morningBriefingAt = morningBriefingAt
            self.eveningBriefingAt = eveningBriefingAt
            self.quietHours = quietHours
            self.schedules = schedules
            self.loops = loops
        }

        enum CodingKeys: String, CodingKey { case nextCheckAt, morningBriefingAt, eveningBriefingAt, quietHours, schedules, loops }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            nextCheckAt = try? c.decodeIfPresent(Int64.self, forKey: .nextCheckAt)
            morningBriefingAt = try? c.decodeIfPresent(Int64.self, forKey: .morningBriefingAt)
            eveningBriefingAt = try? c.decodeIfPresent(Int64.self, forKey: .eveningBriefingAt)
            quietHours = try? c.decodeIfPresent(BotQuietHours.self, forKey: .quietHours)
            schedules = (try? c.decodeIfPresent(LossyArray<BotUpcomingSchedule>.self, forKey: .schedules))?.items ?? []
            loops = (try? c.decodeIfPresent(LossyArray<BotLoop>.self, forKey: .loops))?.items ?? []
        }
    }

    public var botId: String
    public var generatedAt: Int64
    public var proactive: Proactive
    public var needsYou: [BotNeedsYouItem]
    public var done: [BotDoneItem]
    public var quietChecks: QuietChecks
    public var upcoming: Upcoming
    /// Things done on each of the 7 days before today, oldest first (empty from an older daemon).
    public var history: [Int]

    public init(botId: String, generatedAt: Int64 = 0, proactive: Proactive = .init(), needsYou: [BotNeedsYouItem] = [],
                done: [BotDoneItem] = [], quietChecks: QuietChecks = .init(), upcoming: Upcoming = .init(), history: [Int] = []) {
        self.botId = botId
        self.generatedAt = generatedAt
        self.proactive = proactive
        self.needsYou = needsYou
        self.done = done
        self.quietChecks = quietChecks
        self.upcoming = upcoming
        self.history = history
    }

    enum CodingKeys: String, CodingKey { case botId, generatedAt, proactive, needsYou, done, quietChecks, upcoming, history }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        botId = (try? c.decodeIfPresent(String.self, forKey: .botId)) ?? ""
        generatedAt = (try? c.decodeIfPresent(Int64.self, forKey: .generatedAt)) ?? 0
        proactive = (try? c.decodeIfPresent(Proactive.self, forKey: .proactive)) ?? .init()
        needsYou = (try? c.decodeIfPresent(LossyArray<BotNeedsYouItem>.self, forKey: .needsYou))?.items ?? []
        done = (try? c.decodeIfPresent(LossyArray<BotDoneItem>.self, forKey: .done))?.items ?? []
        quietChecks = (try? c.decodeIfPresent(QuietChecks.self, forKey: .quietChecks)) ?? .init()
        upcoming = (try? c.decodeIfPresent(Upcoming.self, forKey: .upcoming)) ?? .init()
        history = (try? c.decodeIfPresent([Int].self, forKey: .history)) ?? []
    }

    /// Done items without the plain turns: what the bot said on its own.
    public var proactiveDone: [BotDoneItem] { done.filter(\.isProactive) }
}

/// Array whose undecodable elements are skipped.
struct LossyArray<Element: Decodable>: Decodable {
    let items: [Element]

    private struct Slot: Decodable {
        let value: Element?
        init(from decoder: Decoder) throws { value = try? Element(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        items = try [Slot](from: decoder).compactMap(\.value)
    }
}

/// Text helpers of the proactive screens, kept here so they are unit tested.
public enum BotProactiveText {
    /// "next check in 12 min", "next check at 08:00" (quiet hours), "checking now".
    public static func nextCheck(_ feed: BotTodayFeed, now: Date = Date()) -> String {
        guard let at = feed.proactive.nextCheckAt else { return "off" }
        let mins = Int(((Double(at) / 1000 - now.timeIntervalSince1970) / 60).rounded(.up))
        if feed.proactive.quietNow { return "quiet until \(clock(at))" }
        if mins <= 0 { return "checking now" }
        if mins < 60 { return "next check in \(mins) min" }
        return "next check at \(clock(at))"
    }

    /// "✦ Proactive · next check in 12 min".
    public static func pill(_ feed: BotTodayFeed, now: Date = Date()) -> String {
        "Proactive · \(nextCheck(feed, now: now))"
    }

    /// The time of day in the user's own format: "23:00" or "11:00 PM", as the system clock.
    public static func clock(_ ms: Int64) -> String { clock(ms, locale: .autoupdatingCurrent) }

    public static func clock(_ ms: Int64, locale: Locale) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000)
            .formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
    }

    /// An hour of the day in the user's own format: "10:00" or "10 AM".
    public static func hour(_ h: Int, locale: Locale = .autoupdatingCurrent, calendar: Calendar = .current) -> String {
        let d = calendar.date(bySettingHour: h, minute: 0, second: 0, of: Date()) ?? Date()
        return d.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
    }

    /// "every 30 min", "every hour", "every 2 hours".
    public static func interval(_ m: Int) -> String {
        if m % 60 == 0 { return m == 60 ? "every hour" : "every \(m / 60) hours" }
        return "every \(m) min"
    }

    /// "Checks in every 30 min · Mail & Calendar, Unanswered messages · morning briefing at 08:00 ·
    /// quiet 22:00 – 08:00", for the New bot sheets.
    public static func summary(_ s: BotProactiveSettings) -> String {
        var parts = ["Checks in \(interval(s.heartbeatMinutes))"]
        if !s.sources.isEmpty { parts.append(s.sources.map(\.label).joined(separator: ", ")) }
        if s.briefings.morning.enabled { parts.append("morning briefing at \(s.briefings.morning.time)") }
        if s.briefings.evening.enabled { parts.append("evening briefing at \(s.briefings.evening.time)") }
        if s.quietHours.enabled { parts.append("quiet \(s.quietHours.label)") }
        return parts.joined(separator: " · ")
    }

    public static func quietChecks(_ n: Int) -> String {
        n == 1 ? "1 quiet check" : "\(n) quiet checks"
    }

    /// Short "Follow-ups" tile value: "2 tomorrow", "1 later", "None".
    public static func followUps(_ loops: [BotLoop], now: Date = Date(), calendar: Calendar = .current) -> String {
        let open = loops.filter { $0.status != .done }
        if open.isEmpty { return "None" }
        let tomorrow = open.filter { l in
            guard let at = l.attentionAt else { return false }
            return calendar.isDateInTomorrow(Date(timeIntervalSince1970: Double(at) / 1000))
        }.count
        if tomorrow > 0 { return "\(tomorrow) tomorrow" }
        return "\(open.count) later"
    }

    /// "due today 15:00", "due Dec 18", "snoozed until 09:00", "" when nothing applies.
    public static func loopDetail(_ l: BotLoop, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let at = l.attentionAt else { return l.sourceRef.map { "From \($0)" } ?? "No due date" }
        let date = Date(timeIntervalSince1970: Double(at) / 1000)
        let prefix = l.status == .snoozed ? "Snoozed until" : (date < now ? "Overdue since" : "Due")
        if calendar.isDateInToday(date) { return "\(prefix) \(clock(at))".replacingOccurrences(of: "Due ", with: "Due today ") }
        if calendar.isDateInTomorrow(date) { return "\(prefix) tomorrow \(clock(at))" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d"
        return "\(prefix) \(f.string(from: date))"
    }

    /// The heartbeat or briefing invite the daemon writes in the home thread (folded in the
    /// conversation, SPEC 13.7).
    public static func isProactivePrompt(_ text: String) -> Bool {
        // The invite starts the text, or follows the daemon's restart note.
        let head = text.prefix(2000)
        return head.contains("[Fondation heartbeat ·") || head.contains("[Fondation morning briefing ·")
            || head.contains("[Fondation evening briefing ·")
    }

    /// A `NOTHING` reply (spaces, `*`, `` ` ``, `_`, quotes and `.` ignored, any case).
    public static func isNothing(_ text: String) -> Bool {
        let junk = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "*`._\"'"))
        let t = text.trimmingCharacters(in: junk)
        return t.isEmpty || t.caseInsensitiveCompare("NOTHING") == .orderedSame
    }
}

/// What a finished home-thread turn of a proactive bot means for notifications (SPEC 13.2):
/// a quiet check is silent, a proactive message notifies with its own text, anything else is an
/// ordinary turn.
public enum BotProactiveNotice: Equatable, Sendable {
    case quiet
    case message(title: String, body: String)
    case ordinary

    public static func decide(before: BotTodayFeed?, after: BotTodayFeed) -> BotProactiveNotice {
        let seen = Set(before?.done.map(\.id) ?? [])
        if let fresh = after.proactiveDone.first(where: { !seen.contains($0.id) }) {
            let title = fresh.kind == "briefing" ? fresh.title : "Proactive"
            return .message(title: title, body: fresh.text ?? fresh.title)
        }
        if after.quietChecks.count > (before?.quietChecks.count ?? 0) { return .quiet }
        return .ordinary
    }

    /// What was already accounted for when the last notice was decided: the proactive items
    /// notified, and the quiet checks counted. Kept apart from the shown feed, which the Today
    /// tab may refresh before the notice is decided.
    public struct Base: Equatable, Sendable {
        public var notified: Set<String>
        public var quietCount: Int
        public var quietSince: Int64?

        public init(notified: Set<String> = [], quietCount: Int = 0, quietSince: Int64? = nil) {
            self.notified = notified
            self.quietCount = quietCount
            self.quietSince = quietSince
        }

        public init(feed: BotTodayFeed?) {
            self.init(notified: Set(feed?.proactiveDone.map(\.id) ?? []), quietCount: feed?.quietChecks.count ?? 0,
                      quietSince: feed?.quietChecks.since)
        }
    }

    /// Same decision against a `Base`: a proactive item not notified yet and written in the last
    /// 3 minutes is the message; one more quiet check (or the first of a new day) is quiet.
    public static func decide(base: Base, after: BotTodayFeed, now: Date = Date()) -> BotProactiveNotice {
        guard after.proactive.enabled || !after.proactiveDone.isEmpty else { return .ordinary }
        let recent = Int64(now.timeIntervalSince1970 * 1000) - 180_000
        if let fresh = after.proactiveDone.first(where: { !base.notified.contains($0.id) && $0.at >= recent }) {
            let title = fresh.kind == "briefing" ? fresh.title : "Proactive"
            return .message(title: title, body: fresh.text ?? fresh.title)
        }
        let q = after.quietChecks
        if q.count > base.quietCount || (q.count > 0 && q.since != base.quietSince) { return .quiet }
        return .ordinary
    }
}

/// A bot's home thread with its proactive turns folded (SPEC 13.7): the heartbeat or briefing
/// invite the daemon writes is not shown, a check that answered `NOTHING` disappears entirely
/// (Today counts it), and the reply of a check that had something to say is marked proactive.
public enum BotProactiveTimeline {
    public struct Folded: Equatable, Sendable {
        public var items: [TurnItem]
        /// Assistant messages written on the bot's own initiative: shown with a "✦ Proactive" badge.
        public var proactiveIds: Set<String>
    }

    public static func fold(_ items: [TurnItem]) -> Folded {
        let promptRuns = Set(items.filter { $0.kind.type == "user_message" && BotProactiveText.isProactivePrompt($0.kind.text ?? "") }
            .map(\.runId))
        guard !promptRuns.isEmpty else { return Folded(items: items, proactiveIds: []) }
        var hiddenRuns: Set<String> = []
        var proactiveIds: Set<String> = []
        for run in promptRuns {
            let replies = items.filter { $0.runId == run && $0.kind.type == "assistant_message" }
            guard let last = replies.last else { continue }
            if last.kind.streaming == true { continue }
            if BotProactiveText.isNothing(last.kind.text ?? last.kind.markdown ?? "") {
                hiddenRuns.insert(run)
            } else {
                proactiveIds.insert(last.id)
            }
        }
        let kept = items.filter { it in
            if hiddenRuns.contains(it.runId) { return false }
            if promptRuns.contains(it.runId), it.kind.type == "user_message" { return false }
            return true
        }
        return Folded(items: kept, proactiveIds: proactiveIds)
    }
}
