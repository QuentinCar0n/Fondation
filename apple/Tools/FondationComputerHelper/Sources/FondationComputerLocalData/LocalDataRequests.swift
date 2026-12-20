import ComputerHelperCore
import Foundation

/// The local data requests: the user's Apple Mail, calendars and reminders, read-only.
///
/// Like `imessage_*`, they are not among the twelve computer tools: the daemon asks for them on
/// a bot's behalf (its `mail_*`, `calendar_events` and `reminders_list` tools, and the Mail &
/// Calendar part of a proactive check), only the daemon process may send them (socket peer
/// check), and the helper never logs what it reads. Error messages are fixed words
/// (`full_disk_access`, `calendar_access`, `reminders_access`, `not_found`...).
public struct LocalDataRequests: Sendable {
    public static let mailList = "local_mail_list"
    public static let mailRead = "local_mail_read"
    public static let mailAccounts = "local_mail_accounts"
    /// Sends (or opens as a draft) one message through Mail.app. The daemon asks for a send
    /// only after the person allowed it on the chat's approval card.
    public static let mailSend = "local_mail_send"
    public static let calendarEvents = "local_calendar_events"
    public static let reminders = "local_reminders"
    public static let status = "local_status"
    public static let requestAccess = "local_request_access"
    public static let tools: Set<String> = [
        mailList, mailRead, mailAccounts, mailSend, calendarEvents, reminders, status, requestAccess,
    ]

    private let mail: MailIndexReader
    private let calendar: CalendarReader
    private let sender: MailSender

    public init(
        mail: MailIndexReader = MailIndexReader(), calendar: CalendarReader = CalendarReader(),
        sender: MailSender = MailSender()
    ) {
        self.mail = mail
        self.calendar = calendar
        self.sender = sender
    }

    /// The router's extra handler: only these names, only from the daemon process (the same
    /// three checks as `imessage_*`). Reads run off the router's task.
    public var routerHandler: RequestRouter.ExtraHandler {
        let requests = self
        return { tool, args, context in
            guard Self.tools.contains(tool) else { return nil }
            guard context.fromDaemon, context.holdsDaemonLock, context.isAppDaemon else {
                return .failure(.permissionMissing, "daemon_only")
            }
            return await requests.handle(tool: tool, args: args)
        }
    }

    /// Chains two extra handlers: the first that knows the name answers.
    public static func chain(
        _ first: @escaping RequestRouter.ExtraHandler, _ second: @escaping RequestRouter.ExtraHandler
    ) -> RequestRouter.ExtraHandler {
        { tool, args, context in
            if let reply = await first(tool, args, context) { return reply }
            return await second(tool, args, context)
        }
    }

    public func handle(tool: String, args: JSONValue) async -> RequestRouter.ExtraReply {
        switch tool {
        case Self.mailList: return await offMain { self.mailList(args) }
        case Self.mailRead: return await offMain { self.mailRead(args) }
        case Self.mailAccounts: return await offMain { self.mailAccounts(args) }
        case Self.mailSend: return await offMain { self.mailSend(args) }
        case Self.calendarEvents: return await offMain { self.events(args) }
        case Self.reminders: return await reminderList(args)
        case Self.status: return .ok(statusValue(calendar: CalendarReader.status(.event), reminders: CalendarReader.status(.reminder)))
        case Self.requestAccess:
            let r = await calendar.requestAccess(
                calendar: args["calendar"]?.boolValue ?? true, reminders: args["reminders"]?.boolValue ?? true)
            return .ok(statusValue(calendar: r.calendar, reminders: r.reminders))
        default: return .failure(.invalidArgs, "unknown")
        }
    }

    private func statusValue(calendar: String, reminders: String) -> JSONValue {
        .object(["mail": .string(mail.status()), "calendar": .string(calendar), "reminders": .string(reminders)])
    }

    // MARK: Mail

    /// `accounts`: the allow list the daemon passes (absent: every account).
    static func accounts(_ args: JSONValue) -> Set<String>? {
        guard case .array(let list)? = args["accounts"] else { return nil }
        return Set(list.compactMap(\.stringValue))
    }

    static func filter(_ args: JSONValue) -> MailFilter {
        MailFilter(
            scope: args["scope"]?.stringValue.flatMap(MailScope.init(rawValue:)) ?? .inbox,
            accounts: accounts(args),
            mailbox: args["mailbox"]?.stringValue,
            from: args["from"]?.stringValue,
            subject: args["subject"]?.stringValue,
            query: args["query"]?.stringValue,
            sinceMs: args["sinceMs"]?.int64Value,
            beforeMs: args["beforeMs"]?.int64Value,
            unreadOnly: args["unreadOnly"]?.boolValue ?? false,
            limit: Int(clamping: args["limit"]?.int64Value ?? 20))
    }

    private func mailList(_ args: JSONValue) -> RequestRouter.ExtraReply {
        do {
            return .ok(Self.json(try mail.search(Self.filter(args))))
        } catch {
            return Self.reply(error)
        }
    }

    private func mailRead(_ args: JSONValue) -> RequestRouter.ExtraReply {
        guard let id = args["id"]?.int64Value else { return .failure(.invalidArgs, "id must be an integer") }
        do {
            let m = try mail.read(
                id: id, maxChars: Int(clamping: args["maxChars"]?.int64Value ?? 8000), allowed: Self.accounts(args))
            return .ok(Self.json(m))
        } catch {
            return Self.reply(error)
        }
    }

    private func mailAccounts(_ args: JSONValue) -> RequestRouter.ExtraReply {
        do {
            return .ok(.object(["accounts": Self.json(try mail.accounts(allowed: Self.accounts(args)))]))
        } catch {
            return Self.reply(error)
        }
    }

    static func outgoing(_ args: JSONValue) -> MailOutgoing? {
        guard let mode = args["mode"]?.stringValue.flatMap(MailOutgoing.Mode.init(rawValue:)) else { return nil }
        func list(_ key: String) -> [String] {
            guard case .array(let a)? = args[key] else { return [] }
            return a.compactMap(\.stringValue)
        }
        return MailOutgoing(
            mode: mode, to: list("to"), cc: list("cc"), bcc: list("bcc"),
            subject: args["subject"]?.stringValue ?? "", body: args["body"]?.stringValue ?? "",
            sender: args["sender"]?.stringValue ?? "")
    }

    private func mailSend(_ args: JSONValue) -> RequestRouter.ExtraReply {
        guard let message = Self.outgoing(args) else { return .failure(.invalidArgs, "mode must be send or draft") }
        do {
            try sender.send(message)
            return .ok(.object([message.mode == .send ? "sent" : "drafted": .bool(true)]))
        } catch {
            switch error {
            case .automationDenied: return .failure(.permissionMissing, "mail_automation")
            case .invalid(let reason): return .failure(.invalidArgs, reason)
            case .mailFailed(let reason): return .failure(.helperUnavailable, "mail_failed: \(reason)")
            }
        }
    }

    static func reply(_ error: MailError) -> RequestRouter.ExtraReply {
        switch error {
        case .noAccess: .failure(.permissionMissing, "full_disk_access")
        case .noMail: .failure(.helperUnavailable, "no_mail")
        case .notFound: .failure(.invalidArgs, "not_found")
        case .unreadable(let reason): .failure(.helperUnavailable, "mail_unreadable: \(reason)")
        }
    }

    // MARK: Calendar

    private func events(_ args: JSONValue) -> RequestRouter.ExtraReply {
        let now = Date()
        let from = args["fromMs"]?.int64Value.map { Date(timeIntervalSince1970: Double($0) / 1000) }
            ?? Calendar.current.startOfDay(for: now)
        let to = args["toMs"]?.int64Value.map { Date(timeIntervalSince1970: Double($0) / 1000) }
            ?? from.addingTimeInterval(2 * 86_400)
        do {
            let rows = try calendar.events(
                from: from, to: to, query: args["query"]?.stringValue,
                limit: Int(clamping: args["limit"]?.int64Value ?? 100))
            return .ok(.object(["events": Self.json(rows)]))
        } catch {
            return Self.reply(error, what: "calendar_access")
        }
    }

    private func reminderList(_ args: JSONValue) async -> RequestRouter.ExtraReply {
        do {
            let rows = try await calendar.reminders(
                includeCompleted: args["includeCompleted"]?.boolValue ?? false,
                limit: Int(clamping: args["limit"]?.int64Value ?? 100))
            return .ok(.object(["reminders": Self.json(rows)]))
        } catch {
            return Self.reply(error, what: "reminders_access")
        }
    }

    static func reply(_ error: CalendarError, what: String) -> RequestRouter.ExtraReply {
        switch error {
        case .noAccess(let status): .failure(.permissionMissing, "\(what): \(status)")
        }
    }

    // MARK: Helpers

    private func offMain(_ work: @escaping @Sendable () -> RequestRouter.ExtraReply) async -> RequestRouter.ExtraReply {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: work()) }
        }
    }

    static func json<T: Encodable>(_ value: T) -> JSONValue {
        (try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))) ?? .null
    }
}

extension JSONValue {
    var int64Value: Int64? {
        switch self {
        case .int(let v): v
        case .uint(let v): Int64(clamping: v)
        case .double(let v): Int64(v)
        default: nil
        }
    }
}
