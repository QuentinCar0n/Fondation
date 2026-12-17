import EventKit
import Foundation

/// One event (`local_calendar_events`). A recurring event comes once per occurrence.
public struct CalendarEventRow: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var startMs: Int64
    public var endMs: Int64
    public var allDay: Bool
    /// The calendar's name ("Work", "Famille").
    public var calendar: String
    public var location: String?
    /// First 500 characters of the notes.
    public var notes: String?
    public var url: String?
    /// Names (or addresses) of the attendees, the organizer first; at most 20.
    public var attendees: [String]
    /// The user's answer when invited: "accepted", "declined", "tentative", "pending".
    public var myStatus: String?
}

public struct ReminderRow: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var list: String
    public var dueMs: Int64?
    public var completed: Bool
    /// 0 none, 1 high, 5 medium, 9 low (EventKit's values).
    public var priority: Int
    public var notes: String?
}

public enum CalendarError: Error, Equatable, Sendable {
    /// The user has not allowed full access ("denied", "not_determined", "write_only", "restricted").
    case noAccess(String)
}

/// Reads every calendar and reminder list of the Mac through EventKit: iCloud, Google,
/// Exchange, CalDAV and subscribed calendars, whatever Calendar shows. Needs the Calendars
/// (and Reminders) access of the helper, asked once with `requestAccess`.
public final class CalendarReader: @unchecked Sendable {
    public static let maxEvents = 300
    public static let maxSpanDays = 92

    private let store = EKEventStore()

    public init() {}

    public static func status(_ type: EKEntityType) -> String {
        switch EKEventStore.authorizationStatus(for: type) {
        case .fullAccess: "ok"
        case .writeOnly: "write_only"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "not_determined"
        @unknown default: "denied"
        }
    }

    /// Shows the system prompts not answered yet; returns the statuses after.
    public func requestAccess(calendar: Bool, reminders: Bool) async -> (calendar: String, reminders: String) {
        if calendar, EKEventStore.authorizationStatus(for: .event) == .notDetermined {
            _ = try? await store.requestFullAccessToEvents()
        }
        if reminders, EKEventStore.authorizationStatus(for: .reminder) == .notDetermined {
            _ = try? await store.requestFullAccessToReminders()
        }
        return (Self.status(.event), Self.status(.reminder))
    }

    /// Events overlapping `[from, to)`, sorted by start. `query` matches the title, the
    /// location and the notes (case ignored).
    public func events(from: Date, to: Date, query: String?, limit: Int) throws(CalendarError) -> [CalendarEventRow] {
        let status = Self.status(.event)
        guard status == "ok" else { throw .noAccess(status) }
        store.refreshSourcesIfNecessary()
        let end = min(to, from.addingTimeInterval(Double(Self.maxSpanDays) * 86_400))
        guard end > from else { return [] }
        let predicate = store.predicateForEvents(withStart: from, end: end, calendars: nil)
        let q = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let bounded = min(max(limit, 1), Self.maxEvents)
        return store.events(matching: predicate)
            .sorted { $0.startDate < $1.startDate }
            .filter { e in
                guard let q, !q.isEmpty else { return true }
                return [e.title, e.location, e.notes].compactMap { $0?.lowercased() }.contains { $0.contains(q) }
            }
            .prefix(bounded)
            .map(Self.row)
    }

    static func row(_ e: EKEvent) -> CalendarEventRow {
        var people: [String] = []
        if let o = e.organizer { people.append(name(o)) }
        for a in e.attendees ?? [] where a.participantType != .room {
            let n = name(a)
            if !people.contains(n) { people.append(n) }
        }
        let me = e.attendees?.first { $0.isCurrentUser }
        return CalendarEventRow(
            id: e.calendarItemIdentifier + "@" + String(Int64(e.startDate.timeIntervalSince1970)),
            title: e.title ?? "",
            startMs: ms(e.startDate),
            endMs: ms(e.endDate),
            allDay: e.isAllDay,
            calendar: e.calendar?.title ?? "",
            location: nonEmpty(e.location),
            notes: nonEmpty(e.notes).map { $0.count > 500 ? String($0.prefix(500)) + "…" : $0 },
            url: e.url?.absoluteString,
            attendees: Array(people.prefix(20)),
            myStatus: me.map { status($0.participantStatus) })
    }

    /// Reminders not completed (or all of them), due first then the rest by list.
    public func reminders(includeCompleted: Bool, limit: Int) async throws(CalendarError) -> [ReminderRow] {
        let status = Self.status(.reminder)
        guard status == "ok" else { throw .noAccess(status) }
        let predicate = includeCompleted
            ? store.predicateForReminders(in: nil)
            : store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        let rows: [ReminderRow] = await withCheckedContinuation { cont in
            store.fetchReminders(matching: predicate) { found in
                cont.resume(returning: (found ?? []).map(Self.row))
            }
        }
        let bounded = min(max(limit, 1), Self.maxEvents)
        return Array(rows.sorted { a, b in
            switch (a.dueMs, b.dueMs) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.list == b.list ? a.title < b.title : a.list < b.list
            }
        }.prefix(bounded))
    }

    static func row(_ r: EKReminder) -> ReminderRow {
        let due = r.dueDateComponents.flatMap { Calendar.current.date(from: $0) }
        return ReminderRow(
            id: r.calendarItemIdentifier,
            title: r.title ?? "",
            list: r.calendar?.title ?? "",
            dueMs: due.map(ms),
            completed: r.isCompleted,
            priority: r.priority,
            notes: nonEmpty(r.notes).map { $0.count > 500 ? String($0.prefix(500)) + "…" : $0 })
    }

    static func name(_ p: EKParticipant) -> String {
        if let n = nonEmpty(p.name) { return n }
        let s = p.url.absoluteString
        return s.hasPrefix("mailto:") ? String(s.dropFirst(7)) : s
    }

    static func status(_ s: EKParticipantStatus) -> String {
        switch s {
        case .accepted: "accepted"
        case .declined: "declined"
        case .tentative: "tentative"
        case .pending: "pending"
        case .delegated: "delegated"
        default: "unknown"
        }
    }

    static func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }

    static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
}
