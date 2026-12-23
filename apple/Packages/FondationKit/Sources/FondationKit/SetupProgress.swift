import Foundation

// First-run setup on the Mac, from install to a first working chat: the steps, what each one
// needs, and the flags that make the guide resumable, skippable and shown once. The state of each
// step is read from the live app (daemon, agents, projects, paired devices), never stored, so the
// guide picks up where the user left off after a quit. Only "finished" is stored. The two optional
// steps (account, phone) come last and never hold up the first chat.

public enum SetupStep: String, CaseIterable, Identifiable, Sendable {
    /// The local Fondation service (`fondationd`) answers.
    case service
    /// Claude Code or Codex is installed and signed in.
    case agent
    /// At least one project folder is added.
    case project
    /// A first chat is open.
    case firstChat
    /// Signed in to Fondation Connect, to reach this Mac from anywhere (optional).
    case account
    /// An iPhone or iPad is paired (optional).
    case phone

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .service: "Fondation service"
        case .agent: "Claude Code or Codex"
        case .project: "Project folder"
        case .firstChat: "First chat"
        case .account: "Fondation Connect"
        case .phone: "iPhone"
        }
    }

    public var isOptional: Bool { self == .account || self == .phone }

    /// The steps that lead to a first chat, in order.
    public static var required: [SetupStep] { allCases.filter { !$0.isOptional } }
    public static var optional: [SetupStep] { allCases.filter(\.isOptional) }
}

/// What the app knows right now, read from the store.
public struct SetupFacts: Equatable, Sendable {
    public var serviceRunning: Bool
    public var agentsReady: Int
    public var projectCount: Int
    public var pairedDevices: Int
    public var threadCount: Int
    public var signedIn: Bool

    public init(serviceRunning: Bool, agentsReady: Int, projectCount: Int, pairedDevices: Int, threadCount: Int, signedIn: Bool = false) {
        self.serviceRunning = serviceRunning
        self.agentsReady = agentsReady
        self.projectCount = projectCount
        self.pairedDevices = pairedDevices
        self.threadCount = threadCount
        self.signedIn = signedIn
    }
}

public enum SetupStepState: Equatable, Sendable {
    case done
    /// The step the user should do now.
    case current
    /// Needs an earlier step first.
    case waiting
    /// Not done and not needed: it can be done at any time.
    case optional
}

public struct SetupProgress: Equatable, Sendable {
    public let facts: SetupFacts

    public init(facts: SetupFacts) {
        self.facts = facts
    }

    public func isDone(_ step: SetupStep) -> Bool {
        switch step {
        case .service: facts.serviceRunning
        case .agent: facts.agentsReady > 0
        case .project: facts.projectCount > 0
        case .firstChat: facts.threadCount > 0
        case .account: facts.signedIn
        case .phone: facts.pairedDevices > 0
        }
    }

    /// First required step not done; nil when the setup is complete.
    public var current: SetupStep? { SetupStep.required.first { !isDone($0) } }

    public func state(_ step: SetupStep) -> SetupStepState {
        if isDone(step) { return .done }
        if step.isOptional { return .optional }
        if step == current { return .current }
        return .waiting
    }

    /// Required steps done: the user can chat.
    public var isReadyToChat: Bool {
        SetupStep.required.filter { $0 != .firstChat }.allSatisfy(isDone)
    }
}

/// Flags of the guide in UserDefaults. `completed` is the existing `onboarding.completed` key, so
/// users who already finished the old welcome never see the guide again.
public enum SetupGuideFlags {
    public static let completedKey = "onboarding.completed"
    public static let inProgressKey = "onboarding.inProgress"

    /// The guide was shown and not finished: show it again at the next launch (resume).
    public static func inProgress(_ d: UserDefaults = .standard) -> Bool { d.bool(forKey: inProgressKey) }

    public static func markShown(_ d: UserDefaults = .standard) {
        if !d.bool(forKey: completedKey) { d.set(true, forKey: inProgressKey) }
    }

    /// Finished or skipped as a whole: never shown again on its own (Help > Welcome still opens it).
    public static func markFinished(_ d: UserDefaults = .standard) {
        d.set(true, forKey: completedKey)
        d.set(false, forKey: inProgressKey)
    }

    /// Whether the app shows the guide at launch: never finished, and either nothing is set up
    /// yet or a previous run was left half way.
    public static func shouldShowAtLaunch(hasProjects: Bool, _ d: UserDefaults = .standard) -> Bool {
        if d.bool(forKey: completedKey) { return false }
        return !hasProjects || inProgress(d)
    }
}

/// Whether the Mac shows the guide at launch. The first guess comes from the shell cached on disk,
/// so the window does not wait for the network; the first live shell from the daemon then settles
/// it once. The cache is keyed by the daemon's URL and can describe another daemon that used the
/// same address, or an older state of this one (projects removed since).
public struct SetupGuideLaunchGate: Equatable, Sendable {
    /// The live answer was applied: later shells never move the guide on their own.
    public private(set) var settled = false

    public init() {}

    /// The guide was opened on purpose (Help > Welcome, FONDATION_WELCOME): live data leaves it.
    public mutating func settle() { settled = true }

    /// First guess at launch. `cachedHasProjects` is nil when nothing is cached.
    public func initial(cachedHasProjects: Bool?, _ d: UserDefaults = .standard) -> Bool {
        SetupGuideFlags.shouldShowAtLaunch(hasProjects: cachedHasProjects ?? false, d)
    }

    /// The first live shell: whether the guide shows, or nil once settled (keep what is shown).
    public mutating func live(hasProjects: Bool, _ d: UserDefaults = .standard) -> Bool? {
        guard !settled else { return nil }
        settled = true
        return SetupGuideFlags.shouldShowAtLaunch(hasProjects: hasProjects, d)
    }
}
