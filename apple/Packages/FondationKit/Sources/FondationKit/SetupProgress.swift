import Foundation

// First-run setup on the Mac, from install to a first working chat: the steps, what each one
// needs, and the flags that make the guide resumable, skippable and shown once. The state of each
// step is read from the live app (daemon, agents, projects, paired devices), never stored, so the
// guide picks up where the user left off after a quit. Only "skipped" and "finished" are stored.

public enum SetupStep: String, CaseIterable, Identifiable, Sendable {
    /// The local Fondation service (`fondationd`) answers.
    case service
    /// Claude Code or Codex is installed and signed in.
    case agent
    /// At least one project folder is added.
    case project
    /// An iPhone or iPad is paired (optional).
    case phone
    /// A first chat is open.
    case firstChat

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .service: "Fondation service"
        case .agent: "Claude Code or Codex"
        case .project: "A project folder"
        case .phone: "Your iPhone (optional)"
        case .firstChat: "Your first chat"
        }
    }

    /// One line under the title while the step is not done.
    public var hint: String {
        switch self {
        case .service: "Fondation runs a small service on this Mac that runs your agents."
        case .agent: "Install one agent and sign in. Fondation uses your own account."
        case .project: "Choose the folder your agent works in."
        case .phone: "Scan a code with the Fondation app to follow chats from your phone."
        case .firstChat: "Ask your agent something in your project."
        }
    }

    public var isOptional: Bool { self == .phone }

    /// SF Symbol of the step.
    public var symbol: String {
        switch self {
        case .service: "server.rack"
        case .agent: "sparkles"
        case .project: "folder"
        case .phone: "iphone"
        case .firstChat: "bubble.left.and.bubble.right"
        }
    }
}

/// What the app knows right now, read from the store.
public struct SetupFacts: Equatable, Sendable {
    public var serviceRunning: Bool
    public var agentsReady: Int
    public var projectCount: Int
    public var pairedDevices: Int
    public var threadCount: Int

    public init(serviceRunning: Bool, agentsReady: Int, projectCount: Int, pairedDevices: Int, threadCount: Int) {
        self.serviceRunning = serviceRunning
        self.agentsReady = agentsReady
        self.projectCount = projectCount
        self.pairedDevices = pairedDevices
        self.threadCount = threadCount
    }
}

public enum SetupStepState: Equatable, Sendable {
    case done
    /// The step the user should do now.
    case current
    /// Needs an earlier step first.
    case waiting
    /// Optional step the user chose to skip.
    case skipped
}

public struct SetupProgress: Equatable, Sendable {
    public let facts: SetupFacts
    public let skipped: Set<SetupStep>

    public init(facts: SetupFacts, skipped: Set<SetupStep> = []) {
        self.facts = facts
        self.skipped = skipped
    }

    public func isDone(_ step: SetupStep) -> Bool {
        switch step {
        case .service: facts.serviceRunning
        case .agent: facts.agentsReady > 0
        case .project: facts.projectCount > 0
        case .phone: facts.pairedDevices > 0
        case .firstChat: facts.threadCount > 0
        }
    }

    /// First step neither done nor skipped; nil when the setup is complete.
    public var current: SetupStep? {
        SetupStep.allCases.first { !isDone($0) && !skipped.contains($0) }
    }

    public func state(_ step: SetupStep) -> SetupStepState {
        if isDone(step) { return .done }
        if skipped.contains(step) { return .skipped }
        if step == current { return .current }
        return .waiting
    }

    /// Required steps done: the user can chat.
    public var isReadyToChat: Bool {
        SetupStep.allCases.filter { !$0.isOptional && $0 != .firstChat }.allSatisfy(isDone)
    }

    public var doneCount: Int { SetupStep.allCases.filter(isDone).count }
}

/// Flags of the guide in UserDefaults. `completed` is the existing `onboarding.completed` key, so
/// users who already finished the old welcome never see the guide again.
public enum SetupGuideFlags {
    public static let completedKey = "onboarding.completed"
    public static let inProgressKey = "onboarding.inProgress"
    public static let skippedKey = "onboarding.skippedSteps"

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

    public static func skipped(_ d: UserDefaults = .standard) -> Set<SetupStep> {
        Set((d.stringArray(forKey: skippedKey) ?? []).compactMap(SetupStep.init(rawValue:)))
    }

    public static func setSkipped(_ steps: Set<SetupStep>, _ d: UserDefaults = .standard) {
        d.set(steps.map(\.rawValue).sorted(), forKey: skippedKey)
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
