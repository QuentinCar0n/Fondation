import Foundation
import Testing
@testable import FondationKit

/// Le composer garde le provider du thread : un thread `replay` ne part jamais vers
/// `claude-default` sans choix explicite d'un modèle Claude disponible.
struct ComposerSendTargetTests {
    private func providers(_ json: String) throws -> [ProviderInstanceStatus] {
        try JSONDecoder().decode([ProviderInstanceStatus].self, from: Data(json.utf8))
    }

    private let both = """
    [{"instance_id":"claude-default","label":"Claude Code","driver_kind":"claude","available":true,"version":null,
      "default_model":"claude-sonnet-4-6","models":[{"id":"claude-sonnet-4-6","label":"Sonnet","context_window":1,"supports_reasoning":true}]},
     {"instance_id":"replay","label":"Replay","driver_kind":"replay","available":true,"version":null,
      "default_model":"replay-v1","models":[{"id":"replay-v1","label":"Replay","context_window":1,"supports_reasoning":false}]}]
    """

    @Test func existingThreadKeepsItsProviderWithoutExplicitPick() throws {
        let t = ComposerSendTarget.resolve(threadProvider: "replay", pickedModel: "claude-opus-5-5",
                                           pickedExplicitly: false, providers: try providers(both), draftProvider: "claude-default")
        #expect(t == .init(provider: "replay", model: nil))
    }

    @Test func explicitPickOfAnotherAvailableProviderSwitches() throws {
        let t = ComposerSendTarget.resolve(threadProvider: "replay", pickedModel: "claude-sonnet-4-6",
                                           pickedExplicitly: true, providers: try providers(both), draftProvider: "claude-default")
        #expect(t == .init(provider: "claude-default", model: "claude-sonnet-4-6"))
    }

    @Test func explicitPickOfDisabledProviderStaysOnThreadProvider() throws {
        let replayOnly = try providers(both).filter { $0.instanceId == "replay" }
        let t = ComposerSendTarget.resolve(threadProvider: "replay", pickedModel: "claude-opus-5-5",
                                           pickedExplicitly: true, providers: replayOnly, draftProvider: "claude-default")
        #expect(t == .init(provider: "replay", model: nil))
    }

    @Test func draftUsesPickedModelProviderOrDefault() throws {
        let p = try providers(both)
        #expect(ComposerSendTarget.resolve(threadProvider: nil, pickedModel: "replay-v1", pickedExplicitly: false,
                                           providers: p, draftProvider: "claude-default") == .init(provider: "replay", model: "replay-v1"))
        #expect(ComposerSendTarget.resolve(threadProvider: nil, pickedModel: "Default", pickedExplicitly: false,
                                           providers: p, draftProvider: "claude-default") == .init(provider: "claude-default", model: nil))
    }

    @Test func pickerShowsThreadModelUnlessUserPickedOne() throws {
        let p = try providers(both)
        #expect(ComposerSendTarget.displayModel(picked: nil, pickedExplicitly: false, threadProvider: "replay",
                                                threadModel: nil, providers: p) == "replay-v1")
        #expect(ComposerSendTarget.displayModel(picked: "claude-opus-5-5", pickedExplicitly: false, threadProvider: "replay",
                                                threadModel: "replay-v1", providers: p) == "replay-v1")
        #expect(ComposerSendTarget.displayModel(picked: "claude-sonnet-4-6", pickedExplicitly: true, threadProvider: "replay",
                                                threadModel: nil, providers: p) == "claude-sonnet-4-6")
        #expect(ComposerSendTarget.displayModel(picked: "claude-opus-5-5", pickedExplicitly: false, threadProvider: nil,
                                                threadModel: nil, providers: p) == "claude-opus-5-5")
    }

    /// Issue #6: a thread left on `replay` by a test daemon, on a daemon without it. The send
    /// follows the picker (or the default provider), never the missing instance.
    @Test func threadOnAMissingInstanceSendsWhatThePickerShows() throws {
        let claudeOnly = try providers(both).filter { $0.instanceId == "claude-default" }
        #expect(ComposerSendTarget.resolve(threadProvider: "replay", pickedModel: "claude-sonnet-4-6", pickedExplicitly: false,
                                           providers: claudeOnly, draftProvider: "claude-default")
                == .init(provider: "claude-default", model: "claude-sonnet-4-6"))
        #expect(ComposerSendTarget.resolve(threadProvider: "replay", pickedModel: nil, pickedExplicitly: false,
                                           providers: claudeOnly, draftProvider: "claude-default")
                == .init(provider: "claude-default", model: nil))
        // A model nobody serves is not sent to the fallback.
        #expect(ComposerSendTarget.resolve(threadProvider: "replay", pickedModel: "replay-v1", pickedExplicitly: false,
                                           providers: claudeOnly, draftProvider: "claude-default")
                == .init(provider: "claude-default", model: nil))
        #expect(ComposerSendTarget.displayModel(picked: "claude-sonnet-4-6", pickedExplicitly: false, threadProvider: "replay",
                                                threadModel: "replay-v1", providers: claudeOnly) == "claude-sonnet-4-6")
        // Providers not loaded yet: keep the thread's own.
        #expect(ComposerSendTarget.resolve(threadProvider: "replay", pickedModel: nil, pickedExplicitly: false,
                                           providers: [], draftProvider: "claude-default") == .init(provider: "replay", model: nil))
        let plan = MobileComposerSend.plan(threadId: "t1", threadProvider: "replay", preferredModel: "",
                                           pickedFor: nil, projectDefaultProvider: nil, providers: claudeOnly)
        #expect(plan.provider == "claude-default")
    }
}
