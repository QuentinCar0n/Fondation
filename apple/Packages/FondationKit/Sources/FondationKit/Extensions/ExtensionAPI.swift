import Foundation

// Wire types of `GET /api/extensions` and `PUT /api/extensions/{id}` (plan
// 2026-12-19-extensions-phases-1-5, task 2.3). Every field is optional on the wire so an
// older or newer daemon still decodes: a missing value takes the default the daemon would use.

/// What an extension may do on the Mac, in the manifest's words (`[permissions]`).
public struct ExtensionPermissions: Codable, Sendable, Equatable, Hashable {
    public var screenCapture: Bool
    public var inputInjection: Bool
    /// "lan", "relay"...
    public var network: [String]
    /// Folders the extension reads or writes.
    public var filesystem: [String]
    /// Starts processes.
    public var processes: Bool
    /// Gives tools to the agents.
    public var agentTools: Bool

    public init(screenCapture: Bool = false, inputInjection: Bool = false, network: [String] = [],
                filesystem: [String] = [], processes: Bool = false, agentTools: Bool = false) {
        self.screenCapture = screenCapture
        self.inputInjection = inputInjection
        self.network = network
        self.filesystem = filesystem
        self.processes = processes
        self.agentTools = agentTools
    }

    enum CodingKeys: String, CodingKey {
        case screenCapture = "screen_capture", inputInjection = "input_injection", network, filesystem, processes
        case agentTools = "agent_tools"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        screenCapture = (try? c.decodeIfPresent(Bool.self, forKey: .screenCapture)) ?? false
        inputInjection = (try? c.decodeIfPresent(Bool.self, forKey: .inputInjection)) ?? false
        network = (try? c.decodeIfPresent([String].self, forKey: .network)) ?? []
        filesystem = (try? c.decodeIfPresent([String].self, forKey: .filesystem)) ?? []
        processes = (try? c.decodeIfPresent(Bool.self, forKey: .processes)) ?? false
        agentTools = (try? c.decodeIfPresent(Bool.self, forKey: .agentTools)) ?? false
    }

    /// Screen or input access: only the Mac may turn such an extension on.
    public var touchesScreenOrInput: Bool { screenCapture || inputInjection }
}

/// One contributed UI piece as the manifest lists it (`[[contributes.surface]]`...).
public struct ExtensionContribution: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public var title: String
    public var placement: String?
    public var platforms: [String]
    /// Icon name (`ExtensionIcon`), and seconds between two renders while the surface is visible.
    public var icon: String?
    public var refreshSeconds: Int?

    public init(id: String, title: String, placement: String? = nil, platforms: [String] = [],
                icon: String? = nil, refreshSeconds: Int? = nil) {
        self.id = id
        self.title = title
        self.placement = placement
        self.platforms = platforms
        self.icon = icon
        self.refreshSeconds = refreshSeconds
    }

    enum CodingKeys: String, CodingKey { case id, title, placement, platforms, icon, refreshSeconds = "refresh_s" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? id
        placement = try? c.decodeIfPresent(String.self, forKey: .placement)
        platforms = (try? c.decodeIfPresent([String].self, forKey: .platforms)) ?? []
        icon = try? c.decodeIfPresent(String.self, forKey: .icon)
        refreshSeconds = try? c.decodeIfPresent(Int.self, forKey: .refreshSeconds)
    }
}

/// The `contributes` table of a manifest. Unknown kinds are ignored.
public struct ExtensionContributions: Codable, Sendable, Equatable, Hashable {
    public var surface: [ExtensionContribution]
    public var launcher: [ExtensionContribution]
    public var settings: [ExtensionContribution]
    public var notice: [ExtensionContribution]
    public var mainPage: [ExtensionContribution]

    public init(surface: [ExtensionContribution] = [], launcher: [ExtensionContribution] = [],
                settings: [ExtensionContribution] = [], notice: [ExtensionContribution] = [],
                mainPage: [ExtensionContribution] = []) {
        self.surface = surface
        self.launcher = launcher
        self.settings = settings
        self.notice = notice
        self.mainPage = mainPage
    }

    enum CodingKeys: String, CodingKey { case surface, launcher, settings, notice, mainPage = "main_page" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func list(_ k: CodingKeys) -> [ExtensionContribution] { (try? c.decodeIfPresent([ExtensionContribution].self, forKey: k)) ?? [] }
        surface = list(.surface)
        launcher = list(.launcher)
        settings = list(.settings)
        notice = list(.notice)
        mainPage = list(.mainPage)
    }
}

/// One entry of `GET /api/extensions`.
public struct ExtensionInfo: Codable, Sendable, Identifiable, Equatable, Hashable {
    public let id: String
    public var name: String
    public var version: String
    public var summary: String
    /// "builtin" (tier A), "declarative" (tier B) or "web".
    public var tier: String
    public var builtin: Bool
    public var removable: Bool
    public var enabled: Bool
    /// Whether this caller may flip `enabled` (false through Connect for screen or input access).
    public var canToggle: Bool
    /// "allowed", "forced_on" or "forced_off" (managed policy).
    public var policy: String
    /// "running", "stopped" or "tripped".
    public var state: String
    public var permissions: ExtensionPermissions
    public var contributes: ExtensionContributions

    public init(id: String, name: String, version: String = "1.0.0", summary: String = "", tier: String = "builtin",
                builtin: Bool = true, removable: Bool = false, enabled: Bool = true, canToggle: Bool = true,
                policy: String = "allowed", state: String = "running",
                permissions: ExtensionPermissions = ExtensionPermissions(),
                contributes: ExtensionContributions = ExtensionContributions()) {
        self.id = id
        self.name = name
        self.version = version
        self.summary = summary
        self.tier = tier
        self.builtin = builtin
        self.removable = removable
        self.enabled = enabled
        self.canToggle = canToggle
        self.policy = policy
        self.state = state
        self.permissions = permissions
        self.contributes = contributes
    }

    enum CodingKeys: String, CodingKey {
        case id, name, version, summary, tier, builtin, removable, enabled, policy, state, permissions, contributes
        case canToggle = "can_toggle"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? id
        version = (try? c.decodeIfPresent(String.self, forKey: .version)) ?? ""
        summary = (try? c.decodeIfPresent(String.self, forKey: .summary)) ?? ""
        tier = (try? c.decodeIfPresent(String.self, forKey: .tier)) ?? "builtin"
        builtin = (try? c.decodeIfPresent(Bool.self, forKey: .builtin)) ?? false
        removable = (try? c.decodeIfPresent(Bool.self, forKey: .removable)) ?? false
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        canToggle = (try? c.decodeIfPresent(Bool.self, forKey: .canToggle)) ?? false
        policy = (try? c.decodeIfPresent(String.self, forKey: .policy)) ?? "allowed"
        state = (try? c.decodeIfPresent(String.self, forKey: .state)) ?? "running"
        permissions = (try? c.decodeIfPresent(ExtensionPermissions.self, forKey: .permissions)) ?? ExtensionPermissions()
        contributes = (try? c.decodeIfPresent(ExtensionContributions.self, forKey: .contributes)) ?? ExtensionContributions()
    }

    /// Stopped after repeated crashes (circuit breaker).
    public var isTripped: Bool { state == "tripped" }
    /// Managed policy decides, the switch is locked.
    public var policyLocked: Bool { policy == "forced_on" || policy == "forced_off" }
}

/// Ids of the extensions the apps know by name. Only bundled extensions appear here.
public enum KnownExtension {
    public static let jumpspace = "dev.fondation.jumpspace"
    public static let automations = "dev.fondation.automations"
}

/// Extensions an older daemon (no `/api/extensions`) has as plain features: the apps treat them
/// as present and enabled, as they did before extensions existed.
public enum LegacyExtensions {
    public static let assumedPresent: Set<String> = [KnownExtension.jumpspace, KnownExtension.automations]
}

/// Why `ExtensionCatalog.setEnabled` failed.
public enum ExtensionToggleError: Error, Equatable, Sendable {
    /// 403 `extension_toggle_mac_only`: screen or input access, changed on the Mac only.
    case macOnly
    /// 409 `extension_policy`: managed policy decides.
    case policy
    /// 404: the daemon has no such extension (or no extension API at all).
    case unknown
    case failed(status: Int, message: String)
}
