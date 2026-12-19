import Foundation

/// One change the user made in a bot's Settings tab. Saved by re-reading the bot first and
/// applying only this change to the fresh copy (`BotSettingsPatch.body(applying:to:)`): `policy`
/// and `limits` are replaced whole by `PATCH /api/bots/{id}`, so a body built from an older copy
/// would undo a change saved meanwhile.
public enum BotSettingsChange: Equatable, Sendable {
    case name(String)
    case avatar(String)
    case persona(String)
    case engine(providerInstanceId: String, model: String)
    /// A native engine (P2): the daemon calls `vendor` itself with the key stored as `secretId`.
    case nativeEngine(vendor: String, model: String, secretId: String)
    case mode(BotMode)
    case addApp(String)
    case removeApp(String)
    case addFolder(String)
    case removeFolder(String)
    case approvalTimeoutSecs(Int)
    case autoResume(Bool)
    case maxTurnSecs(Int)
    case maxActionsPerTurn(Int)
    case maxCostUsdPerDay(Double)
}

public enum BotSettingsPatch {
    /// `PATCH /api/bots/{id}` body applying `change` to `bot` (fresh from the daemon), with every
    /// other field of `policy` or `limits` as the daemon has it. nil when the change is already
    /// there (nothing to send).
    public static func body(applying change: BotSettingsChange, to bot: Bot, home: String = NSHomeDirectory()) -> [String: Any]? {
        var policy = bot.policy
        var limits = bot.limits
        switch change {
        case .name(let v):
            return v == bot.name ? nil : ["name": v]
        case .avatar(let v):
            return v == bot.avatar ? nil : ["avatar": v]
        case .persona(let v):
            return v == bot.persona ? nil : ["persona": v]
        case .engine(let provider, let model):
            if bot.engine.kind == "provider", bot.engine.providerInstanceId == provider, bot.engine.model == model { return nil }
            return ["engine": ["kind": "provider", "providerInstanceId": provider, "model": model]]
        case .nativeEngine(let vendor, let model, let secretId):
            if bot.engine == .native(vendor: vendor, model: model, secretId: secretId) { return nil }
            return ["engine": ["kind": "native", "vendor": vendor, "model": model, "secretId": secretId]]
        case .mode(let m):
            return m == bot.mode ? nil : ["mode": m.wire]
        case .addApp(let id):
            guard !id.isEmpty, !policy.allowedApps.contains(id) else { return nil }
            policy.allowedApps.append(id)
        case .removeApp(let id):
            guard policy.allowedApps.contains(id) else { return nil }
            policy.allowedApps.removeAll { $0 == id }
        case .addFolder(let raw):
            let path = normalizedFolder(raw, home: home)
            guard !path.isEmpty, !policy.allowedFolders.contains(where: { normalizedFolder($0, home: home) == path }) else { return nil }
            policy.allowedFolders.append(path)
        case .removeFolder(let path):
            guard policy.allowedFolders.contains(path) else { return nil }
            policy.allowedFolders.removeAll { $0 == path }
        case .approvalTimeoutSecs(let s):
            guard s != policy.approvalTimeoutSecs else { return nil }
            policy.approvalTimeoutSecs = s
        case .autoResume(let on):
            guard on != policy.autoResume else { return nil }
            policy.autoResume = on
        case .maxTurnSecs(let s):
            guard s != limits.maxTurnSecs else { return nil }
            limits.maxTurnSecs = s
        case .maxActionsPerTurn(let n):
            guard n != limits.maxActionsPerTurn else { return nil }
            limits.maxActionsPerTurn = n
        case .maxCostUsdPerDay(let d):
            guard d != limits.maxCostUsdPerDay else { return nil }
            limits.maxCostUsdPerDay = d
        }
        if policy != bot.policy {
            return ["policy": ["allowedApps": policy.allowedApps, "allowedFolders": policy.allowedFolders,
                               "approvalTimeoutSecs": policy.approvalTimeoutSecs, "autoResume": policy.autoResume]]
        }
        return ["limits": ["maxTurnSecs": limits.maxTurnSecs, "maxActionsPerTurn": limits.maxActionsPerTurn,
                           "maxCostUsdPerDay": limits.maxCostUsdPerDay]]
    }

    /// `~` and `~/x` under `home`, trailing slashes dropped: the daemon stores folders this way.
    public static func normalizedFolder(_ raw: String, home: String) -> String {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if p == "~" { p = home } else if p.hasPrefix("~/") { p = home + String(p.dropFirst(1)) }
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Toast after a save, from the bot the daemon answered with (what was really stored).
    public static func confirmation(for change: BotSettingsChange, saved bot: Bot) -> String {
        switch change {
        case .name: "Name saved"
        case .avatar: "Avatar saved"
        case .persona: "Persona saved"
        case .engine, .nativeEngine: "Engine set to \(bot.engine.model ?? bot.engine.providerInstanceId ?? bot.engine.kind)"
        case .mode: "Mode set to \(bot.mode.title)"
        case .addApp, .removeApp: "Allowed apps saved (\(bot.policy.allowedApps.count))"
        case .addFolder, .removeFolder: "Allowed folders saved (\(bot.policy.allowedFolders.count))"
        case .approvalTimeoutSecs: "Approval timeout set to \(minutesText(bot.policy.approvalTimeoutSecs)) min"
        case .autoResume: bot.policy.autoResume ? "The bot resumes on its own" : "The bot waits for you to resume it"
        case .maxTurnSecs: "Turn duration set to \(minutesText(bot.limits.maxTurnSecs)) min"
        case .maxActionsPerTurn: "Actions per turn set to \(bot.limits.maxActionsPerTurn)"
        case .maxCostUsdPerDay: "Spending per day set to $\(dollarsText(bot.limits.maxCostUsdPerDay))"
        }
    }

    /// Seconds as minutes, without rounding a value that is not a whole minute ("1.5").
    public static func minutesText(_ secs: Int) -> String {
        secs % 60 == 0 ? String(secs / 60) : String(format: "%.1f", Double(secs) / 60)
    }

    /// Dollars as the daemon has them: "5" for a whole amount, "2.50" otherwise.
    public static func dollarsText(_ d: Double) -> String {
        d == d.rounded() && abs(d) < 1e12 ? String(Int(d)) : String(format: "%.2f", d)
    }
}

/// Commit rule of a number field in the bot settings: the value is sent once, only when the user
/// typed something other than what the field shows, and never twice for the same commit (Return
/// then focus loss).
public enum BotNumberDraft {
    /// Value to save when the user commits `draft`; nil when nothing must be sent: the draft is the
    /// shown value (a non-whole value from the daemon stays untouched), is not a whole number, or
    /// is the value already sent.
    public static func valueToSend(draft: String, shown: String, lastSent: Int?, range: ClosedRange<Int>) -> Int? {
        let d = draft.trimmingCharacters(in: .whitespaces)
        guard d != shown, let v = Int(d) else { return nil }
        let clamped = min(max(v, range.lowerBound), range.upperBound)
        if clamped == lastSent { return nil }
        if let shownInt = Int(shown), clamped == shownInt { return nil }
        return clamped
    }
}
