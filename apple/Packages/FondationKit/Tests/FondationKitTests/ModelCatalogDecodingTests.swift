import Foundation
import Testing
@testable import FondationKit

/// Le démon envoie, par modèle, les efforts du manifeste T3 et l'effort par défaut ; un démon ancien
/// ne les envoie pas et le décodage reste valide.
struct ModelCatalogDecodingTests {
    private let json = """
    [{"instance_id":"claude-augura","label":"Claude Augura","driver_kind":"claude","available":true,"version":"2.1.346",
      "default_model":"claude-opus-5-5",
      "models":[{"id":"claude-opus-5-5","label":"Claude Opus 5.5","context_window":1000000,"supports_reasoning":true,
                 "supports_fast_mode":true,"efforts":["low","medium","high","xhigh","max"],"default_effort":"medium"},
                {"id":"claude-sonnet-5-5","label":"Claude Sonnet 5.5","context_window":1000000,"supports_reasoning":true,
                 "supports_fast_mode":false,"efforts":["low","medium","high","xhigh","max"],"default_effort":"high"},
                {"id":"legacy","label":"Old","context_window":1,"supports_reasoning":true}],
      "config_dir":"~/.claude-augura"},
     {"instance_id":"claude-default","label":"Claude","driver_kind":"claude","available":true,"version":"2.1.346",
      "default_model":"claude-opus-5-5",
      "models":[{"id":"claude-opus-5-5","label":"Claude Opus 5.5","context_window":1000000,"supports_reasoning":true}],
      "config_dir":"~/.claude"}]
    """

    @Test func effortsAndDefaultsDecode() throws {
        let p = try JSONDecoder().decode([ProviderInstanceStatus].self, from: Data(json.utf8))
        let opus = try #require(p[0].models.first)
        #expect(opus.efforts == ["low", "medium", "high", "xhigh", "max"])
        #expect(opus.defaultEffort == "medium")
        #expect(p[0].models[1].defaultEffort == "high")
        #expect(p[0].models[2].efforts == nil && p[0].models[2].defaultEffort == nil)
    }

    @Test func secondAccountKeepsAQualifiedKeyAndTheBareModelReachesTheCLI() throws {
        let p = try JSONDecoder().decode([ProviderInstanceStatus].self, from: Data(json.utf8))
        let key = ComposerSendTarget.key(instance: "claude-augura", model: "claude-opus-5-5", providers: p)
        #expect(key == "claude-augura|claude-opus-5-5")
        let t = ComposerSendTarget.resolve(threadProvider: nil, pickedModel: key, pickedExplicitly: true,
                                           providers: p, draftProvider: "claude-default")
        #expect(t == .init(provider: "claude-augura", model: "claude-opus-5-5"))
        let bare = ComposerSendTarget.resolve(threadProvider: nil, pickedModel: "claude-opus-5-5", pickedExplicitly: true,
                                              providers: p, draftProvider: "codex-default")
        #expect(bare == .init(provider: "claude-default", model: "claude-opus-5-5"))
    }
}
