import Foundation

/// The native engine a bot editor is building: vendor, model and the vault name of the key.
/// The rules the apps apply before the daemon sees it: a vendor switch picks the vendor's
/// default model and resets `secretId` to the vendor's own fixed key name (Ruling T13: a bot
/// never uses another vendor's key, so a custom name never follows a switch).
public struct NativeEngineDraft: Equatable, Sendable {
    public var vendor: String
    public var model: String
    public var secretId: String

    public init(vendor: String, model: String, secretId: String) {
        self.vendor = vendor
        self.model = model
        self.secretId = secretId
    }

    /// The draft of a stored native engine; nil for any other kind.
    public init?(engine: BotEngineDTO) {
        guard engine.isNative else { return nil }
        self.init(vendor: engine.vendor ?? "", model: engine.model ?? "", secretId: engine.secretId ?? "")
    }

    /// A new draft: the first vendor whose key is stored, else the first vendor.
    public static func initial(in vendors: [NativeVendorInfo]) -> NativeEngineDraft? {
        guard let v = vendors.first(where: \.hasKey) ?? vendors.first else { return nil }
        return NativeEngineDraft(vendor: v.vendor, model: v.defaultModel, secretId: v.secretId)
    }

    public var engine: BotEngineDTO { .native(vendor: vendor, model: model, secretId: secretId) }

    /// Switches to `vendor`: its default model and its fixed key name. The same vendor, or one
    /// the daemon does not list, changes nothing.
    public mutating func select(vendor: String, in vendors: [NativeVendorInfo]) {
        guard vendor != self.vendor, let v = vendors.first(where: { $0.vendor == vendor }) else { return }
        self.vendor = v.vendor
        model = v.defaultModel
        secretId = v.secretId
    }

    /// The vendor's models, plus the draft's own model when the daemon no longer lists it (a
    /// stored engine is shown as it is).
    public func modelOptions(in vendors: [NativeVendorInfo]) -> [String] {
        var models = vendors.first(where: { $0.vendor == vendor })?.models ?? []
        if !model.isEmpty, !models.contains(model) { models.append(model) }
        return models
    }

    /// The key line on iPhone and iPad: where the key is when it is stored (the vault of the Mac
    /// that runs the daemon, `host`), else what to paste. The key never stays on the device.
    public static func keyHint(hasKey: Bool, host: String, label: String) -> String {
        hasKey ? "Saved on \(host)" : "Paste your \(label) key"
    }

    /// The key as it is sent: without the spaces or line breaks a paste brings around it.
    public static func trimmedKey(_ key: String) -> String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Whether the key field keeps what was typed after a failed save. Only when the daemon never
    /// answered: no connection (status 0), or a gateway status (502, 503, 504) without the
    /// daemon's `code`, from a relay or tunnel in between. The user can try again without pasting
    /// the key a second time. Any answer of the daemon is a refusal and the field is cleared.
    public static func keepsKeyAfterSaveFailure(_ error: BotsAPIError) -> Bool {
        if error.status == 0 { return true }
        return [502, 503, 504].contains(error.status) && error.code == nil
    }

    /// What is wrong with a value typed in the key field, before it is sent: a URL or a secret
    /// reference is not a key (same rule as the voice key in Settings), checked on the trimmed
    /// key. nil when it may be sent.
    public static func keyInputProblem(_ key: String) -> String? {
        let k = trimmedKey(key)
        return k.contains("://") || k.hasPrefix("op:") ? "Enter an API key, not a URL or secret reference." : nil
    }

    /// A warning for a daily cost limit (in dollars, `limits.maxCostUsdPerDay`) the daemon reads
    /// as 0: it rounds the cap to whole cents (`limit_cents`), and a 0 cap refuses every request,
    /// so the bot cannot run.
    public static func costLimitWarning(_ limitUsd: Double) -> String? {
        (limitUsd * 100).rounded() >= 1 ? nil : "A limit of $0 refuses every request: this bot cannot run. Set at least $1."
    }
}

/// Where the editor shows a native engine refusal.
public enum NativeEngineField: Equatable, Sendable {
    /// The engine choice itself (Provider or Native API).
    case engine
    case vendor
    case model
    /// The API key row: its state, the field and its buttons.
    case key
}

public extension NativeRefusal {
    /// The field the refusal is shown under; nil for one shown at the form level. The daemon
    /// sends `local_token_required` for every guarded bot write (create, mode, policy, engine,
    /// inbox...), so it is no field's (I6). A key route's refusal is shown in the key row anyway.
    var field: NativeEngineField? {
        switch self {
        case .modelVendorMismatch, .unpricedModel: .model
        case .invalidSecretId, .badKey, .vaultNotReady: .key
        case .unknownVendor: .vendor
        case .engineUnavailable: .engine
        case .localTokenRequired: nil
        }
    }
}

public extension BotSettingsChange {
    /// Whether the change sets a native engine: its editor then draws the vendor, model and key
    /// rows a refusal can be shown under.
    var setsNativeEngine: Bool {
        if case .nativeEngine = self { return true }
        return false
    }
}
