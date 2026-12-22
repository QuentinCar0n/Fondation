import Foundation
import Testing
@testable import FondationKit

/// Composer iOS : un thread `replay` ne part jamais vers `claude-default` à cause de la préférence
/// de modèle globale ; seul un choix explicite pour ce thread, d'un provider disponible, change le provider.
struct MobileComposerSendTests {
    private func providers(_ json: String) throws -> [ProviderInstanceStatus] {
        try JSONDecoder().decode([ProviderInstanceStatus].self, from: Data(json.utf8))
    }

    private let both = """
    [{"instance_id":"claude-default","label":"Claude Code","driver_kind":"claude","available":true,"version":null,
      "default_model":"claude-sonnet-4-6","models":[{"id":"claude-sonnet-4-6","label":"Sonnet","context_window":1,"supports_reasoning":true}]},
     {"instance_id":"replay","label":"Replay","driver_kind":"replay","available":true,"version":null,
      "default_model":"replay-v1","models":[{"id":"replay-v1","label":"Replay","context_window":1,"supports_reasoning":false}]}]
    """

    private let replayOnly = """
    [{"instance_id":"claude-default","label":"Claude Code","driver_kind":"claude","available":false,"version":null,
      "default_model":"claude-sonnet-4-6","models":[{"id":"claude-sonnet-4-6","label":"Sonnet","context_window":1,"supports_reasoning":true}]},
     {"instance_id":"replay","label":"Replay","driver_kind":"replay","available":true,"version":null,
      "default_model":"replay-v1","models":[{"id":"replay-v1","label":"Replay","context_window":1,"supports_reasoning":false}]}]
    """

    @Test func globalPreferenceDoesNotMoveAThread() throws {
        let p = MobileComposerSend.plan(threadId: "thr_a", threadProvider: "replay", preferredModel: "claude-sonnet-4-6",
                                        pickedFor: nil, projectDefaultProvider: "claude-default", providers: try providers(both))
        #expect(p == .init(provider: "replay", model: nil))
    }

    @Test func pickForAnotherThreadDoesNotCount() throws {
        let p = MobileComposerSend.plan(threadId: "thr_a", threadProvider: "replay", preferredModel: "claude-sonnet-4-6",
                                        pickedFor: "thr_b", projectDefaultProvider: nil, providers: try providers(both))
        #expect(p.provider == "replay")
    }

    @Test func explicitPickForThisThreadHandsOff() throws {
        let p = MobileComposerSend.plan(threadId: "thr_a", threadProvider: "replay", preferredModel: "claude-sonnet-4-6",
                                        pickedFor: "thr_a", projectDefaultProvider: nil, providers: try providers(both))
        #expect(p == .init(provider: "claude-default", model: "claude-sonnet-4-6"))
    }

    @Test func explicitPickOfDisabledProviderStaysOnThread() throws {
        let p = MobileComposerSend.plan(threadId: "thr_a", threadProvider: "replay", preferredModel: "claude-opus-5-5",
                                        pickedFor: "thr_a", projectDefaultProvider: nil, providers: try providers(replayOnly))
        #expect(p == .init(provider: "replay", model: nil))
    }

    @Test func draftUsesAvailableProjectProviderNotClaudeDefault() throws {
        let p = MobileComposerSend.plan(threadId: nil, threadProvider: nil, preferredModel: "",
                                        pickedFor: nil, projectDefaultProvider: "claude-default", providers: try providers(replayOnly))
        #expect(p == .init(provider: "replay", model: nil))
        let q = MobileComposerSend.plan(threadId: nil, threadProvider: nil, preferredModel: "claude-opus-5-5",
                                        pickedFor: nil, projectDefaultProvider: nil, providers: try providers(replayOnly))
        #expect(q == .init(provider: "replay", model: nil))
    }

    @Test func draftFollowsAvailablePickedModel() throws {
        let p = MobileComposerSend.plan(threadId: nil, threadProvider: nil, preferredModel: "replay-v1",
                                        pickedFor: "draft", projectDefaultProvider: "claude-default", providers: try providers(both))
        #expect(p == .init(provider: "replay", model: "replay-v1"))
    }

    @Test func pickerShowsTheThreadModel() throws {
        let ps = try providers(both)
        #expect(MobileComposerSend.shownModel(threadId: "thr_a", threadProvider: "replay", threadModel: nil,
                                              preferredModel: "claude-sonnet-4-6", pickedFor: nil, providers: ps) == "replay-v1")
        #expect(MobileComposerSend.shownModel(threadId: "thr_a", threadProvider: "replay", threadModel: "replay-v1",
                                              preferredModel: "claude-sonnet-4-6", pickedFor: "thr_a", providers: ps) == "claude-sonnet-4-6")
        #expect(MobileComposerSend.shownModel(threadId: nil, threadProvider: nil, threadModel: nil,
                                              preferredModel: "claude-sonnet-4-6", pickedFor: nil, providers: ps) == "claude-sonnet-4-6")
    }

    @Test func turnOptionsCarryEffortAndThinkingForClaude() {
        let o = MobileComposerSend.turnOptions(effort: "xhigh", thinking: false, shownModel: "claude-opus-5-5",
                                               shownModelProvider: "Claude")
        #expect(o.effort == "xhigh")
        #expect(o.thinking == false)
        #expect(TurnModelOptionsPayload.json(effort: o.effort, thinking: o.thinking)?["thinking"] as? Bool == false)
    }

    @Test func fastModeFollowsTheClaudeCatalog() {
        #expect(TurnModelOptionsPayload.claudeModelSupportsFastMode("claude-opus-5-5"))
        #expect(TurnModelOptionsPayload.claudeModelSupportsFastMode("claude-fable-5-2"))
        // Opus 5.6: Fast mode only on Google Cloud, never through the Claude CLI.
        #expect(!TurnModelOptionsPayload.claudeModelSupportsFastMode("claude-opus-5-6"))
        #expect(!TurnModelOptionsPayload.claudeModelSupportsFastMode("claude-work|claude-opus-5-6"))
        #expect(!TurnModelOptionsPayload.claudeModelSupportsFastMode("claude-sonnet-5-5"))
    }

    @Test func turnOptionsDropThinkingForReplay() {
        let o = MobileComposerSend.turnOptions(effort: "low", thinking: true, shownModel: "replay-v1",
                                               shownModelProvider: "Replay")
        #expect(o.effort == "low")
        #expect(o.thinking == nil)
    }

    @Test func turnOptionsGuessClaudeByPrefixAndRejectUnknownEffort() {
        let o = MobileComposerSend.turnOptions(effort: "turbo", thinking: true, shownModel: "claude-x", shownModelProvider: nil)
        #expect(o.effort == nil)
        #expect(o.thinking == true)
        #expect(MobileComposerSend.turnOptions(effort: "max", thinking: true, shownModel: nil, shownModelProvider: nil).thinking == nil)
    }

    @Test func fastAndAgentFollowTheModelDescriptor() {
        let a = MobileComposerSend.fastAndAgent(fast: true, supportsFast: true, agentPick: "plan", agents: ["build", "plan"])
        #expect(a.fastMode == true)
        #expect(a.agent == "plan")
        let b = MobileComposerSend.fastAndAgent(fast: true, supportsFast: false, agentPick: "x", agents: ["build", "plan"])
        #expect(b.fastMode == nil)
        #expect(b.agent == "build")
        let c = MobileComposerSend.fastAndAgent(fast: false, supportsFast: true, agentPick: "plan", agents: [])
        #expect(c.fastMode == false)
        #expect(c.agent == nil)
    }
}
