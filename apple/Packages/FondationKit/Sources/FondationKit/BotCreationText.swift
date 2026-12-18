import Foundation

// [BOT-8] Words and small rules of the two-step New bot sheet, shared by the Mac and iOS:
// 1 Choose a starting point, 2 Make it yours, then 3 Reach it from (optional).

public enum BotCreationText {
    public static let startTitle = "Choose a starting point"
    public static let personalizeTitle = "Make it yours"
    public static let channelsTitle = "Reach it from"
    public static let channelsSubtitle = "Talk to it from your phone. You can skip this and set it up later in its settings."

    /// One human sentence per template: what the bot is for, never a bundle id.
    public static func sentence(_ t: BotTemplate) -> String {
        switch t {
        case .assistant: "Keeps your mail, calendar, notes and files in order."
        case .opsNight: "Runs builds and tests while you are away, then leaves a report."
        case .appOperator: "Drives the apps you allow, one careful step at a time."
        case .empty, .unknown: "Start blank and choose everything yourself."
        }
    }

    /// The tint behind a template's mascot: four of the eight bot tints, by position (their names
    /// belong to `BotAvatar`).
    public static func tint(_ t: BotTemplate) -> BotTint {
        let index = switch t {
        case .assistant: 3
        case .opsNight: 5
        case .appOperator: 0
        case .empty, .unknown: 6
        }
        let all = BotTint.allCases
        return all[index % all.count]
    }

    /// Name shown when the field is left empty.
    public static func suggestedName(_ t: BotTemplate) -> String {
        switch t {
        case .assistant: "Assistant"
        case .opsNight: "Night Ops"
        case .appOperator: "App Operator"
        case .empty, .unknown: "My bot"
        }
    }

    /// "Create Ops"; "Create bot" when the name is empty or too long for a button.
    public static func createTitle(name: String) -> String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty || n.count > 20 ? "Create bot" : "Create \(n)"
    }

    /// Names of the native vendors while the daemon's list is not loaded.
    static let vendorLabels = ["anthropic": "Anthropic", "xai": "xAI", "openai": "OpenAI"]

    /// "Claude · Opus 5.5" for the collapsed engine line; nil while the engine is incomplete.
    public static func engineSummary(_ e: BotEngineDTO, providers: [ProviderInstanceStatus],
                                     vendors: [NativeVendorInfo] = []) -> String? {
        guard let model = e.model, !model.isEmpty else { return nil }
        if e.isNative {
            guard let vendor = e.vendor, !vendor.isEmpty else { return nil }
            let label = vendors.first { $0.vendor == vendor }?.label ?? vendorLabels[vendor] ?? vendor
            return "\(label) · \(model)"
        }
        guard e.kind == "provider", let id = e.providerInstanceId, !id.isEmpty else { return nil }
        let p = providers.first { $0.instanceId == id }
        let modelLabel = p?.models.first { $0.id == model }?.label ?? model
        return "\(p?.label ?? id) · \(modelLabel)"
    }

    /// `PATCH /api/bots/{id}` body that leaves the new bot with exactly `wanted` as allowed apps,
    /// every other policy field as the daemon set it. nil when the template's apps already match.
    public static func appsPatch(for bot: Bot, wanted: [String]) -> [String: Any]? {
        guard bot.policy.allowedApps != wanted else { return nil }
        let p = bot.policy
        return ["policy": ["allowedApps": wanted, "allowedFolders": p.allowedFolders,
                           "approvalTimeoutSecs": p.approvalTimeoutSecs, "autoResume": p.autoResume]]
    }
}
