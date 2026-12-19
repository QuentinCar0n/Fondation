import Foundation
import SwiftUI
import Testing
@testable import FondationKit

/// Marques des fournisseurs ACP (logos officiels), statut de la liste de modèles et noms courts.
struct ProviderBrandTests {
    private let json = """
    [{"instance_id":"opencode-acp","label":"Work","driver_kind":"acp","available":true,"version":"acp-v1",
      "default_model":"azure/gpt-6-sol","brand":"opencode","binary":"/opt/homebrew/bin/opencode",
      "model_source":"agent","models_refreshed_at":1765900000,
      "models":[{"id":"azure/gpt-6-sol","label":"GPT-6 Sol","upstream":"Azure","context_window":200000,"supports_reasoning":true},
                {"id":"openrouter/z-ai/glm-5.3:free","label":"GLM 5.3 (free)","upstream":"OpenRouter","context_window":200000,"supports_reasoning":true}]},
     {"instance_id":"gemini-acp","label":"Gemini CLI (ACP)","driver_kind":"acp","available":true,"version":"acp-v1",
      "default_model":null,"brand":"gemini","model_source":"signin","auth_required":"external","models":[]},
     {"instance_id":"claude-default","label":"Claude Code","driver_kind":"claude","available":true,"version":"2.1",
      "default_model":"claude-opus-5-5","models":[{"id":"claude-opus-5-5","label":"Claude Opus 5.5","context_window":1,"supports_reasoning":true}]}]
    """

    private func providers() throws -> [ProviderInstanceStatus] {
        try JSONDecoder().decode([ProviderInstanceStatus].self, from: Data(json.utf8))
    }

    @Test func decodesBrandSourceAndUpstream() throws {
        let p = try providers()
        #expect(p[0].brand == "opencode")
        #expect(p[0].binary == "/opt/homebrew/bin/opencode")
        #expect(p[0].logoKey == "opencode")
        #expect(p[0].models[0].upstream == "Azure")
        #expect(p[0].models[0].routeSubtitle == "Azure · azure/gpt-6-sol")
        #expect(p[2].logoKey == "claude", "a non-ACP provider uses its driver kind")
        #expect(p[2].models[0].upstream == nil)
    }

    @Test func versionTagPrefixesOnlyNumbers() throws {
        let p = try providers()
        #expect(p[0].versionTag == "acp-v1", "never \"vacp-v1\"")
        #expect(p[2].versionTag == "v2.1")
    }

    @Test func modelStatusSaysWhatIsMissing() throws {
        let p = try providers()
        #expect(p[0].modelStatusText == "2 models")
        #expect(p[0].modelsListedText()?.hasPrefix("Listed live by Work") == true)
        #expect(p[1].modelStatusText == "Sign in to load models", "no fake \"1 models\"")
        #expect(p[1].modelStatusHelp?.contains("sign-in") == true)
        #expect(p[2].modelStatusText == "1 model")
        #expect(p[2].modelStatusHelp == nil)
    }

    @Test func resolvesBrandsFromHints() throws {
        #expect(ProviderBrand.resolve("acp", "OpenCode (ACP)") == .opencode)
        #expect(ProviderBrand.resolve("gemini-acp") == .gemini)
        #expect(ProviderBrand.resolve("kiro-cli") == .kiro)
        #expect(ProviderBrand.resolve("Pi") == .pi)
        #expect(ProviderBrand.resolve("api-proxy") == nil, "pi only as a whole word")
        #expect(ProviderBrand.resolve("acp", "Muse") == .muse)
        #expect(ProviderBrand.resolve("acp", "My agent") == nil)
        #expect(ProviderBrand.opencode.hasVectorMark && ProviderBrand.gemini.hasVectorMark)
        #expect(!ProviderBrand.claude.hasVectorMark, "Claude keeps the T3 icon of the apps")
        // A renamed instance finds its brand through the daemon list.
        ProviderBrand.register(try providers())
        #expect(ProviderBrand.resolve("Work") == .opencode)
    }

    @Test func initialsDropTheParenthesis() {
        #expect(ProviderInitialsMark.initials("Gemini CLI (ACP)") == "GC")
        #expect(ProviderInitialsMark.initials("Muse") == "MU")
    }

    @Test func officialPathsParse() {
        let r = CGRect(x: 0, y: 0, width: 16, height: 16)
        for path in [BrandPaths.opencodeFrame, BrandPaths.geminiSpark, BrandPaths.kiroGhost, BrandPaths.piTop] {
            let b = path.path(in: r).boundingRect
            #expect(b.width > 4 && b.width <= 16.01 && b.height <= 16.01, "\(b)")
        }
    }
}
