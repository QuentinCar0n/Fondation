import Foundation
import Testing
@testable import FondationKit

/// First-run guide: step states read from live facts, resume and skip flags.
struct SetupProgressTests {
    private func facts(service: Bool = true, agents: Int = 0, projects: Int = 0, paired: Int = 0, threads: Int = 0, signedIn: Bool = false) -> SetupFacts {
        SetupFacts(serviceRunning: service, agentsReady: agents, projectCount: projects, pairedDevices: paired, threadCount: threads,
                   signedIn: signedIn)
    }

    @Test func cleanMacStartsWithTheService() {
        let p = SetupProgress(facts: facts(service: false))
        #expect(p.current == .service)
        #expect(p.state(.service) == .current)
        #expect(p.state(.agent) == .waiting)
        #expect(!p.isReadyToChat)
    }

    @Test func stepsFollowInOrder() {
        #expect(SetupProgress(facts: facts()).current == .agent)
        #expect(SetupProgress(facts: facts(agents: 1)).current == .project)
        #expect(SetupProgress(facts: facts(agents: 1, projects: 2)).current == .firstChat)
        #expect(SetupProgress(facts: facts(agents: 1, projects: 2)).isReadyToChat)
    }

    /// The account and the phone never hold up the first chat.
    @Test func optionalStepsNeverBlock() {
        let p = SetupProgress(facts: facts(agents: 1, projects: 1))
        #expect(p.state(.account) == .optional)
        #expect(p.state(.phone) == .optional)
        #expect(p.current == .firstChat)
        #expect(SetupProgress(facts: facts(service: false)).state(.phone) == .optional)
    }

    @Test func optionalStepsShowDone() {
        let p = SetupProgress(facts: facts(paired: 1, signedIn: true))
        #expect(p.state(.account) == .done)
        #expect(p.state(.phone) == .done)
        #expect(p.current == .agent)
    }

    @Test func completeSetupHasNoCurrentStep() {
        #expect(SetupProgress(facts: facts(agents: 2, projects: 1, threads: 3)).current == nil)
    }

    @Test func requiredStepsComeFirst() {
        #expect(SetupStep.required == [.service, .agent, .project, .firstChat])
        #expect(SetupStep.optional == [.account, .phone])
        #expect(SetupStep.allCases == SetupStep.required + SetupStep.optional)
    }

    @Test func flagsResumeAndFinish() throws {
        let d = try #require(UserDefaults(suiteName: "SetupProgressTests.\(UUID().uuidString)"))
        // Clean install: shown.
        #expect(SetupGuideFlags.shouldShowAtLaunch(hasProjects: false, d))
        // A user with projects who never saw the guide is left alone.
        #expect(!SetupGuideFlags.shouldShowAtLaunch(hasProjects: true, d))
        // Shown, a project added, then quit: shown again (resume).
        SetupGuideFlags.markShown(d)
        #expect(SetupGuideFlags.shouldShowAtLaunch(hasProjects: true, d))
        // Finished or skipped: never again on its own.
        SetupGuideFlags.markFinished(d)
        #expect(!SetupGuideFlags.shouldShowAtLaunch(hasProjects: false, d))
        #expect(!SetupGuideFlags.inProgress(d))
        // Opening it again from Help does not put it back in progress.
        SetupGuideFlags.markShown(d)
        #expect(!SetupGuideFlags.inProgress(d))
    }

    @Test func completedKeyIsTheExistingWelcomeKey() {
        // Users who finished the old welcome must not see the guide again.
        #expect(SetupGuideFlags.completedKey == "onboarding.completed")
    }

    @Test func liveShellCorrectsAStaleCacheOnce() throws {
        let d = try #require(UserDefaults(suiteName: "SetupProgressTests.\(UUID().uuidString)"))
        var gate = SetupGuideLaunchGate()
        // The cache (an earlier daemon on the same URL) says "1 project": no guide at first...
        #expect(gate.initial(cachedHasProjects: true, d) == false)
        // ...the live daemon has none: the guide shows.
        #expect(gate.live(hasProjects: false, d) == true)
        #expect(gate.settled)
        // Later shells never move it on their own (a project added from the guide keeps it open).
        #expect(gate.live(hasProjects: true, d) == nil)
    }

    @Test func liveShellHidesAGuideTheCacheGuessed() throws {
        let d = try #require(UserDefaults(suiteName: "SetupProgressTests.\(UUID().uuidString)"))
        var gate = SetupGuideLaunchGate()
        // Nothing cached: first guess is "show"; the live daemon has projects: hide.
        #expect(gate.initial(cachedHasProjects: nil, d) == true)
        #expect(gate.live(hasProjects: true, d) == false)
    }

    @Test func liveShellKeepsAResumedGuide() throws {
        let d = try #require(UserDefaults(suiteName: "SetupProgressTests.\(UUID().uuidString)"))
        SetupGuideFlags.markShown(d)
        var gate = SetupGuideLaunchGate()
        #expect(gate.initial(cachedHasProjects: true, d) == true)
        #expect(gate.live(hasProjects: true, d) == true)
    }

    @Test func liveShellNeverShowsAFinishedGuide() throws {
        let d = try #require(UserDefaults(suiteName: "SetupProgressTests.\(UUID().uuidString)"))
        SetupGuideFlags.markFinished(d)
        var gate = SetupGuideLaunchGate()
        #expect(gate.initial(cachedHasProjects: nil, d) == false)
        #expect(gate.live(hasProjects: false, d) == false)
    }
}
