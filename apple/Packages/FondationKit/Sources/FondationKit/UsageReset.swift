import Foundation

// Usage-limit resets a provider offers, shared by the Mac and the iPhone: the offer
// (`reset_credits` of GET /api/usage/limits), the words, and the call that uses one
// (POST /api/usage/limits/reset-credit, crates/fondation-remote/src/usage_limit_reset.rs).
// The button is UsageResetCard (UsageResetCard.swift).

/// Resets banked on an account.
public struct UsageResetCredits: Decodable, Equatable, Sendable {
    /// One kind of reset the account can use now.
    public struct Option: Decodable, Equatable, Sendable {
        public let id: String
        public let kind: String
        public let availableCount: Int
        public let expiresAtMs: Int64?
        enum CodingKeys: String, CodingKey {
            case id, kind, availableCount = "available_count", expiresAtMs = "expires_at_ms"
        }
    }

    public let availableCount: Int
    public let nextExpiresAtMs: Int64?
    /// Empty for a provider with a single kind of reset (Codex).
    public let options: [Option]

    enum CodingKeys: String, CodingKey {
        case availableCount = "available_count", nextExpiresAtMs = "next_expires_at_ms", options
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        availableCount = try c.decode(Int.self, forKey: .availableCount)
        nextExpiresAtMs = try c.decodeIfPresent(Int64.self, forKey: .nextExpiresAtMs)
        options = try c.decodeIfPresent([Option].self, forKey: .options) ?? []
    }

    /// One button each. Empty when the provider offers nothing.
    public var choices: [UsageResetChoice] {
        guard availableCount > 0 else { return [] }
        if options.isEmpty {
            return [UsageResetChoice(creditId: nil, kind: .usage, count: availableCount, expiresAtMs: nextExpiresAtMs)]
        }
        return options.filter { $0.availableCount > 0 }.map {
            UsageResetChoice(creditId: $0.id, kind: .init(rawValue: $0.kind) ?? .usage, count: $0.availableCount, expiresAtMs: $0.expiresAtMs)
        }
    }

    /// Short form of the environment card: "2 resets · expires in 2d 3h".
    public func compactSummary(nowMs: Int64) -> String {
        UsageResetChoice(creditId: nil, kind: .usage, count: availableCount, expiresAtMs: nextExpiresAtMs).summary(nowMs: nowMs)
    }
}

/// One reset the user can use, and its words.
public struct UsageResetChoice: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case session, weekly, fable, full
        /// A provider that does not say which limits it refills.
        case usage
    }

    /// Sent back to the daemon; nil lets the provider pick.
    public let creditId: String?
    public let kind: Kind
    public let count: Int
    public let expiresAtMs: Int64?
    public var id: String { creditId ?? kind.rawValue }

    public var title: String {
        switch kind {
        case .session: String(localized: "5-hour reset")
        case .weekly: String(localized: "Weekly reset")
        case .fable: String(localized: "Fable reset")
        case .full: String(localized: "Full reset")
        case .usage: String(localized: "Usage reset")
        }
    }

    /// What it does.
    public var detail: String {
        switch kind {
        case .session: String(localized: "Refills your 5-hour limit now.")
        case .weekly: String(localized: "Refills your weekly limit now.")
        case .fable: String(localized: "Refills your Fable limit now and gives back what Fable used on your weekly limit.")
        case .full: String(localized: "Refills your 5-hour and weekly limits now.")
        case .usage: String(localized: "Refills your current limits now.")
        }
    }

    /// "1 reset", "2 resets · expires in 2d 3h".
    public func summary(nowMs: Int64) -> String {
        let resets = count == 1 ? String(localized: "1 reset") : String(localized: "\(count) resets")
        guard let expiresAtMs, expiresAtMs > nowMs,
              let left = UsageRingMath.countdown(resetsAtMs: expiresAtMs, nowMs: nowMs) else { return resets }
        return String(localized: "\(resets) · expires in \(left)")
    }

    /// How full the limits this reset refills are now, 0...1: the button starts from there.
    /// `remaining` holds the percent left of each window of the account, by window id.
    public func level(remaining: [String: Int]) -> Double {
        let named: Int? = switch kind {
        case .session: remaining["five_hour"]
        case .weekly: remaining["seven_day"]
        case .fable: remaining["seven_day_fable"]
        case .full, .usage: nil
        }
        // The extra-usage cap is money, not a limit a reset refills.
        let lowest = remaining.filter { $0.key != "monthly_spend" }.values.min()
        return min(1, max(0, Double(named ?? lowest ?? 0) / 100))
    }
}

/// The daemon's answer to one attempt.
public struct UsageResetAnswer: Equatable, Sendable {
    public enum Outcome: String, Sendable {
        case reset, alreadyRedeemed = "already_redeemed", nothingToReset = "nothing_to_reset"
        case noCredit = "no_credit", failed, unconfirmed, busy
    }

    public let outcome: Outcome
    public let message: String
    /// The attempt is over. When false, trying again must send the same attempt.
    public let settled: Bool

    public init(outcome: Outcome, message: String, settled: Bool) {
        self.outcome = outcome
        self.message = message
        self.settled = settled
    }

    /// The limits were refilled, now or by an earlier try of this attempt.
    public var refilled: Bool { outcome == .reset || outcome == .alreadyRedeemed }

    static let unconfirmed = UsageResetAnswer(
        outcome: .unconfirmed,
        message: String(localized: "The reset was not confirmed. Check your limits in a moment, then try again."),
        settled: false)

    /// Reads an answer. Whatever does not clearly say what happened stays unconfirmed.
    static func parse(status: Int, data: Data) -> UsageResetAnswer {
        struct Body: Decodable { let outcome: String, message: String, settled: Bool }
        if let b = try? JSONDecoder().decode(Body.self, from: data) {
            guard let outcome = Outcome(rawValue: b.outcome) else { return .unconfirmed }
            let words: String = switch outcome {
            case .reset: String(localized: "Limits refilled.")
            case .alreadyRedeemed: String(localized: "This reset had already gone through.")
            case .nothingToReset: String(localized: "No limit to refill right now. Nothing was used.")
            case .noCredit: String(localized: "This account has no reset left. Nothing was used.")
            case .busy: String(localized: "Another reset is in progress. Try again in a moment.")
            case .failed, .unconfirmed: b.message
            }
            return UsageResetAnswer(outcome: outcome, message: words, settled: b.settled)
        }
        // A refusal before anything was sent (or a daemon from before resets worked: 501) is plain text.
        guard (400..<500).contains(status) || status == 501 else { return .unconfirmed }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let readable = !text.isEmpty && text.count < 300 && !text.hasPrefix("<")
        return UsageResetAnswer(outcome: .failed, message: readable ? text : String(localized: "Couldn't use the reset."), settled: true)
    }
}

/// Uses resets. Keeps the id of an attempt whose outcome is not known, so that trying again can
/// never spend a second reset, even from another screen.
@MainActor
public enum UsageResetClient {
    private static var open: [String: String] = [:]

    static func attempt(for key: String) -> String {
        if let id = open[key] { return id }
        let id = UUID().uuidString.lowercased()
        open[key] = id
        return id
    }

    static func close(_ key: String) { open[key] = nil }

    public static func use(_ choice: UsageResetChoice, account: String, base: URL) async -> UsageResetAnswer {
        let key = "\(base.absoluteString)|\(account)|\(choice.id)"
        var body = ["account": account, "attempt_id": attempt(for: key)]
        body["credit_id"] = choice.creditId
        var req = URLRequest(url: base.appendingPathComponent("api/usage/limits/reset-credit"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(body)
        guard let (data, response) = try? await DaemonClient.shared.data(for: req) else { return .unconfirmed }
        let answer = UsageResetAnswer.parse(status: (response as? HTTPURLResponse)?.statusCode ?? 0, data: data)
        if answer.settled { close(key) }
        return answer
    }
}
