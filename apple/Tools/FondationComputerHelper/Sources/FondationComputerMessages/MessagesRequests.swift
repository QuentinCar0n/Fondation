import ComputerHelperCore
import Foundation

/// Reply of an `imessage_*` request, before it becomes a `HelperResponse`.
public enum MessagesReply: Equatable, Sendable {
    case ok(JSONValue)
    case error(code: String, message: String)
}

/// The two requests of the iMessage channel (P3).
///
/// They are not `fondation-computer` tools: they are not in `HelperTools.all`, the daemon
/// never lists them to a model, and the router asks here only after the twelve tools, without
/// the policy checks (plan decision 10). Only the daemon process may call them (socket peer
/// check, the token alone is not enough), and `imessage_send` honours the global stop.
///
/// Error messages are fixed words (`full_disk_access`, `automation_messages`, `daemon_only`,
/// `daemon_lock`, `daemon_job`, ...): never a message text, a handle or osascript's output.
public struct MessagesRequests: Sendable {
    public static let poll = "imessage_poll"
    public static let send = "imessage_send"
    public static let tools: Set<String> = [poll, send]

    /// Default number of rows per poll when `limit` is absent.
    static let defaultLimit = 200
    /// Longest text one `imessage_send` takes, in UTF-16 units (the daemon sends 4096-unit
    /// chunks).
    static let maxTextUnits = 20_000
    /// Longest handle (an email address or a phone number).
    static let maxHandleUnits = 320

    private let reader: ChatDBReader
    private let sender: MessagesSender

    public init(reader: ChatDBReader = ChatDBReader(path: ChatDBReader.defaultPath),
                sender: MessagesSender = MessagesSender()) {
        self.reader = reader
        self.sender = sender
    }

    /// `nil`: `tool` is not an `imessage_*` request.
    public static func handle(tool: String, args: JSONValue) -> MessagesReply? {
        MessagesRequests().handle(tool: tool, args: args)
    }

    /// Refusal for a caller that is not the Fondation daemon (fixed text).
    public static let notDaemon = RequestRouter.ExtraReply.failure(.permissionMissing, "daemon_only")
    /// Refusal for a signed `fondationd` that does not hold the app daemon's `daemon.lock`
    /// (a second daemon on another data directory, final review I2), or when nobody holds it.
    public static let notLockHolder = RequestRouter.ExtraReply.failure(.permissionMissing, "daemon_lock")
    /// Refusal for a peer that is not the process of the launchd job
    /// `com.ultra.fondation.daemon` on the app's data directory, or when that job is absent,
    /// not running or unreadable (review of d102bf9, I1).
    public static let notDaemonJob = RequestRouter.ExtraReply.failure(.permissionMissing, "daemon_job")

    /// The router's extra handler. In order: only the two `imessage_*` names; only from the
    /// daemon (`context.fromDaemon`, a bot shell holding the token is refused); only from the
    /// holder of the app daemon's `daemon.lock` (`context.holdsDaemonLock`); only from the
    /// process of the app daemon's launchd job (`context.isDaemonJob`); `imessage_send`
    /// refused while the global stop is on (`imessage_poll` is not). The blocking work
    /// (SQLite, osascript) runs on a global queue, never on the router's task. An unknown
    /// code (none today) becomes `invalid_args`.
    public var routerHandler: RequestRouter.ExtraHandler {
        let requests = self
        return { tool, args, context in
            guard Self.tools.contains(tool) else { return nil }
            guard context.fromDaemon else { return Self.notDaemon }
            guard context.holdsDaemonLock else { return Self.notLockHolder }
            guard context.isDaemonJob else { return Self.notDaemonJob }
            if tool == Self.send, context.stopped {
                return .failure(HelperFailure.stopped.code, HelperFailure.stopped.message)
            }
            let reply = await withCheckedContinuation { (cont: CheckedContinuation<MessagesReply?, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: requests.handle(tool: tool, args: args))
                }
            }
            switch reply {
            case nil:
                return nil
            case .ok(let value)?:
                return .ok(value)
            case .error(let code, let message)?:
                return .failure(HelperErrorCode(rawValue: code) ?? .invalidArgs, message)
            }
        }
    }

    public func handle(tool: String, args: JSONValue) -> MessagesReply? {
        switch tool {
        case Self.poll: return handlePoll(args)
        case Self.send: return handleSend(args)
        default: return nil
        }
    }

    private func handlePoll(_ args: JSONValue) -> MessagesReply {
        let after: Int64?
        switch args["afterRowid"] {
        case nil, .null?: after = nil
        case .int(let v)?: after = v
        default: return .error(code: "invalid_args", message: "afterRowid must be an integer or null")
        }
        let limit: Int
        switch args["limit"] {
        case nil, .null?: limit = Self.defaultLimit
        case .int(let v)?: limit = Int(clamping: v)
        case .uint?: limit = ChatDBReader.maxLimit
        default: return .error(code: "invalid_args", message: "limit must be an integer")
        }
        do {
            let result = try reader.poll(afterRowid: after, limit: limit)
            return .ok(try Self.json(result))
        } catch let error as ChatDBError {
            return Self.reply(error)
        } catch {
            return .error(code: "invalid_args", message: "bad result")
        }
    }

    private func handleSend(_ args: JSONValue) -> MessagesReply {
        guard let handle = args["handle"]?.stringValue, Self.validHandle(handle) else {
            return .error(code: "invalid_args", message: "bad handle")
        }
        guard let text = args["text"]?.stringValue, Self.validText(text) else {
            return .error(code: "invalid_args", message: "bad text")
        }
        do {
            try sender.send(handle: handle, text: text)
            return .ok(.emptyObject)
        } catch {
            // Typed throws: `error` is a `MessagesSendError`.
            return Self.reply(error)
        }
    }

    static func validHandle(_ handle: String) -> Bool {
        !handle.isEmpty && handle.utf16.count <= maxHandleUnits && !handle.hasPrefix("-")
            && !handle.unicodeScalars.contains { $0.properties.generalCategory == .control
                || $0 == " " }
    }

    static func validText(_ text: String) -> Bool {
        !text.isEmpty && text.utf16.count <= maxTextUnits && !text.unicodeScalars.contains("\0")
    }

    public static func reply(_ error: ChatDBError) -> MessagesReply {
        switch error {
        case .noAccess:
            return .error(code: "permission_missing", message: "full_disk_access")
        case .unreadable(let reason):
            return .error(code: "helper_unavailable", message: "chat_db_unreadable: \(reason)")
        }
    }

    public static func reply(_ error: MessagesSendError) -> MessagesReply {
        switch error {
        case .automationDenied:
            return .error(code: "permission_missing", message: "automation_messages")
        case .messagesFailed(let reason):
            return .error(code: "helper_unavailable", message: "messages_failed: \(reason)")
        }
    }

    private static func json<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }
}
