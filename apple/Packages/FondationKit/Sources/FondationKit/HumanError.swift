import Foundation

// Human errors first (design review 2026-12-18, [THR-2], [CORE-4]): a clear title, the cause in
// one line, the raw text kept for "Details". One mapping from the daemon's error codes, shared by
// the Mac and iOS.

/// An error as the user reads it: title, one-line cause, raw text behind "Details".
public struct HumanError: Equatable, Sendable {
    /// Short title: "Sign in to Claude", "This chat's folder is missing".
    public let title: String
    /// What happened, in one line.
    public let cause: String
    /// The raw text (JSON body, stderr), nil when it says nothing more than the cause.
    public let details: String?
    /// Retrying the same thing can work (network, limits, busy servers).
    public let retryable: Bool

    public init(title: String, cause: String, details: String? = nil, retryable: Bool = true) {
        self.title = title
        self.cause = cause
        self.details = details
        self.retryable = retryable
    }
}

public enum HumanErrors {
    /// Longest cause, in characters, before it is cut.
    static let causeMaxLength = 160

    /// The error of a failed turn or a refused request, from the daemon's `code` and `message`.
    /// `agent`: the provider's name ("Claude", "Replay (Deterministic)"), nil for "The agent".
    public static func describe(code: String?, message: String?, detail: String? = nil,
                                agent: String? = nil) -> HumanError {
        let code = (code ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let raw = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = shortName(agent)
        let kind = Kind(code: code)
        let parsed = cause(from: raw)
        let causeText = parsed ?? kind.fallbackCause(name: name)
        var extra: [String] = []
        if !raw.isEmpty, raw != causeText { extra.append(raw) }
        if let d = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty { extra.append(d) }
        return HumanError(title: kind.title(name: name), cause: causeText,
                          details: extra.isEmpty ? nil : extra.joined(separator: "\n\n"),
                          retryable: kind.retryable)
    }

    /// Title alone for a code (thread lists, banners).
    public static func title(code: String?, agent: String? = nil) -> String {
        Kind(code: (code ?? "").lowercased()).title(name: shortName(agent))
    }

    /// "Replay (Deterministic)" -> "Replay"; nil or empty -> "The agent".
    public static func shortName(_ agent: String?) -> String {
        var s = (agent ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = s.firstIndex(of: "("), open > s.startIndex {
            s = String(s[..<open]).trimmingCharacters(in: .whitespaces)
        }
        return s.isEmpty ? "The agent" : s
    }

    /// One readable line out of a raw message: the `message` of a JSON body (top level or under
    /// `error`), else its HTTP status ("The provider returned an error (500)."), else the first
    /// line of plain text. Nil when there is nothing to say.
    public static func cause(from raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let start = text.firstIndex(where: { $0 == "{" }),
           let end = text.lastIndex(of: "}"), start < end,
           let data = String(text[start...end]).data(using: .utf8),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let m = jsonMessage(object) { return oneLine(m) }
            if let status = jsonStatus(object) ?? httpStatus(in: text) {
                return "The provider returned an error (\(status))."
            }
            return "The provider returned an error."
        }
        return oneLine(text)
    }

    // MARK: - Codes

    /// Families of daemon error codes (crates/fondation-providers, crates/fondation-remote).
    enum Kind: Equatable {
        case signIn, usageLimit, rateLimit, overloaded, network, threadDirMissing, worktreeFailed
        case sessionMissing, modelUnavailable, contextTooLong, needsUpdate, stopped, noOutput
        case interrupted, restarted, verification, providerMissing, forbidden, notFound, generic

        init(code: String) {
            switch code {
            case "auth", "provider_auth", "unauthorized", "sign_in", "missing_api_key", "token_refused":
                self = .signIn
            case "usage_limit", "paused_usage_limit", "quota", "monthly_limit", "run_quota",
                 "subscription_sharing_usage_limit_exceeded":
                self = .usageLimit
            case "rate_limit": self = .rateLimit
            case "overloaded": self = .overloaded
            case "network", "timeout", "handshake_timeout": self = .network
            case "thread_dir_missing", "thr_missing": self = .threadDirMissing
            case "worktree_failed": self = .worktreeFailed
            case "session_missing", "resume_target_not_found": self = .sessionMissing
            case "model_not_found", "model_vendor_mismatch": self = .modelUnavailable
            case "context_window_exceeded": self = .contextTooLong
            case "cli_option", "permission_tool": self = .needsUpdate
            case "provider_exited", "killed", "crash_early", "crash_partial": self = .stopped
            case "provider_no_output": self = .noOutput
            case "interrupted": self = .interrupted
            case RestartResume.code: self = .restarted
            case "provider_verification": self = .verification
            case "provider_not_found": self = .providerMissing
            case "forbidden": self = .forbidden
            case "not_found": self = .notFound
            default: self = .generic
            }
        }

        func title(name: String) -> String {
            switch self {
            case .signIn: return name == "The agent" ? "Sign in needed" : "Sign in to \(name)"
            case .usageLimit: return "\(name) usage limit reached"
            case .rateLimit: return "\(name) is rate limited"
            case .overloaded: return "\(name) is busy"
            case .network: return "\(name) can't reach its servers"
            case .threadDirMissing: return "This chat's folder is missing"
            case .worktreeFailed: return "Couldn't prepare the worktree"
            case .sessionMissing: return "Previous session not found"
            case .modelUnavailable: return "Model not available"
            case .contextTooLong: return "This chat is too long for the model"
            case .needsUpdate: return "\(name) needs an update"
            case .stopped: return "\(name) stopped before finishing"
            case .noOutput: return "\(name) stopped answering"
            case .interrupted: return "Turn interrupted"
            case .restarted: return "Interrupted by restart"
            case .verification: return "Account needs verification"
            case .providerMissing: return "Account not found"
            case .forbidden: return "Not allowed on this connection"
            case .notFound: return "Not found"
            case .generic: return "\(name) couldn't respond"
            }
        }

        func fallbackCause(name: String) -> String {
            switch self {
            case .signIn: return "\(name) isn't signed in on this Mac."
            case .usageLimit: return "Try again later."
            case .rateLimit: return "Too many requests. Try again in a minute."
            case .overloaded: return "The provider's servers are overloaded. Try again in a minute."
            case .network: return "Check the Mac's network connection."
            case .threadDirMissing: return "The folder was moved or deleted. Restore it or move the chat to another project."
            case .worktreeFailed: return "Git couldn't create the worktree for this chat."
            case .sessionMissing: return "Send again to start a new session."
            case .modelUnavailable: return "Pick another model for this account."
            case .contextTooLong: return "Start a new chat or compact this one."
            case .needsUpdate: return "Update the agent's command line tool, then try again."
            case .stopped: return "The agent stopped without finishing the turn."
            case .noOutput: return "The agent sent nothing for too long."
            case .interrupted: return "The turn was stopped."
            case .restarted: return "Fondation restarted while this turn was running."
            case .verification: return "Verify the account, then try again."
            case .providerMissing: return "This chat's account no longer exists. Pick another one."
            case .forbidden: return "This device isn't allowed to do that."
            case .notFound: return "It may have been deleted."
            case .generic: return "It stopped without giving a reason."
            }
        }

        var retryable: Bool {
            switch self {
            case .threadDirMissing, .modelUnavailable, .needsUpdate, .providerMissing, .forbidden, .notFound,
                 .contextTooLong:
                return false
            default:
                return true
            }
        }
    }

    // MARK: - Parsing

    private static func jsonMessage(_ object: [String: Any]) -> String? {
        func text(_ v: Any?) -> String? {
            guard let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return s
        }
        if let nested = object["error"] as? [String: Any] {
            if let m = text(nested["message"]) ?? text(nested["detail"]) { return m }
        }
        return text(object["message"]) ?? text(object["error"]) ?? text(object["detail"])
    }

    private static func jsonStatus(_ object: [String: Any]) -> Int? {
        for key in ["status", "status_code", "statusCode", "http_status"] {
            if let n = object[key] as? Int, (400..<600).contains(n) { return n }
        }
        if let nested = object["error"] as? [String: Any] { return jsonStatus(nested) }
        return nil
    }

    /// A 4xx or 5xx status written in the text ("API Error: 500 {...}").
    private static func httpStatus(in text: String) -> Int? {
        let pattern = /\b([45]\d\d)\b/
        guard let m = text.firstMatch(of: pattern) else { return nil }
        return Int(m.1)
    }

    /// First non-empty line, cut at `causeMaxLength`.
    static func oneLine(_ s: String) -> String {
        let line = s.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        guard line.count > causeMaxLength else { return line }
        return String(line.prefix(causeMaxLength - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
}
