import Foundation
import Testing
@testable import FondationSpeech

/// Signal de test : `seconds` de son (sinus 220 Hz) ou de silence, 16 kHz.
private func tone(_ seconds: Double, amp: Float = 0.2) -> [Float] {
    (0..<Int(seconds * 16_000)).map { amp * sin(Float($0) * 2 * .pi * 220 / 16_000) }
}
private func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * 16_000)) }

struct ChunkingTests {
    @Test func cutsOnSilenceAfterTheMinimum() {
        var c = AudioChunker(minSeconds: 4, maxSeconds: 20)
        var out = c.append(tone(2) + silence(1))        // trop court : pas de coupe
        #expect(out.isEmpty)
        out = c.append(tone(2) + silence(1))            // 6 s, silence de 1 s : coupe
        #expect(out.count == 1)
        #expect(out[0].index == 0 && out[0].start == 0)
        #expect(out[0].end > 5.0 && out[0].end < 6.0)   // au milieu du silence
        #expect(out[0].hasSpeech)
        let last = c.flush()
        #expect(last?.index == 1)
        #expect(abs((last?.start ?? 0) - out[0].end) < 0.001)   // segments contigus
    }

    @Test func forcesACutAtTheMaximum() {
        var c = AudioChunker(minSeconds: 3, maxSeconds: 10)
        let out = c.append(tone(25))
        #expect(out.count == 2)
        #expect(out.allSatisfy { $0.duration <= 10.01 })
        let total = out.map(\.samples.count).reduce(0, +) + (c.flush()?.samples.count ?? 0)
        #expect(total == 25 * 16_000)                   // aucun échantillon perdu
    }

    @Test func silenceOnlyChunksAreMarked() {
        var c = AudioChunker(minSeconds: 1, maxSeconds: 5)
        let out = c.append(silence(6))
        #expect(!out.isEmpty)
        #expect(out.allSatisfy { !$0.hasSpeech })
    }

    @Test func longDictationStaysUnderApiLimits() {
        var c = AudioChunker()
        var chunks: [AudioChunk] = []
        for _ in 0..<30 { chunks += c.append(tone(8) + silence(0.8)) }   // ~4 min
        if let l = c.flush() { chunks.append(l) }
        #expect(chunks.count > 8)
        #expect(chunks.allSatisfy { WAVCodec.encode($0.samples).count < 25 * 1024 * 1024 && $0.duration <= 24.01 })
        #expect(chunks.map(\.index) == Array(0..<chunks.count))
    }

    @Test func wavRoundTrip() throws {
        let s = tone(0.5)
        let wav = WAVCodec.encode(s)
        #expect(wav.count == 44 + s.count * 2)
        let d = try #require(WAVCodec.decode(wav))
        #expect(d.sampleRate == 16_000 && d.samples.count == s.count)
        #expect(zip(d.samples, s).allSatisfy { abs($0 - $1) < 0.001 })
        #expect(WAVCodec.resample(tone(1), from: 48_000).count == 16_000 / 3)
    }
}

struct LanguageTests {
    @Test func explicitChoiceWins() {
        #expect(DictationLanguage.resolve(.fr, lastDetected: .en, preferred: ["en-US"]) == .fr)
        #expect(DictationLanguage.resolve(.en, preferred: ["fr-FR"]) == .en)
    }

    @Test func autoUsesLastDetectedThenPreferredLanguages() {
        #expect(DictationLanguage.resolve(.auto, lastDetected: .fr, preferred: ["en-US"]) == .fr)
        #expect(DictationLanguage.resolve(.auto, preferred: ["de-DE", "fr-CA", "en-US"]) == .fr)
        #expect(DictationLanguage.resolve(.auto, preferred: ["en_GB"]) == .en)
        #expect(DictationLanguage.resolve(.auto, preferred: ["ja-JP"]) == .en)
    }

    @Test func detectsFrenchAndEnglish() {
        #expect(DictationLanguage.detect("Peux-tu ouvrir le fichier de configuration et corriger la fonction ?") == .fr)
        #expect(DictationLanguage.detect("Please refactor the composer view so the button shows a waveform.") == .en)
        #expect(DictationLanguage.detect("ok") == nil)
        #expect(DictationLanguage.auto.isoCode == nil && DictationLanguage.fr.localeIdentifier == "fr-FR")
    }

    @Test func vocabularyParsing() {
        #expect(DictationPrefs.parseVocabulary("SwiftUI, Fondation\nswiftui ;  pull   request,,") == ["SwiftUI", "Fondation", "pull request"])
        let merged = DictationBuiltinVocabulary.merged(["xcode", "Soma"])
        #expect(merged.first == "xcode" && merged.contains("Soma") && !merged.contains("Xcode"))
    }
}

struct FallbackTests {
    private func avail(apple: Bool = true, network: Bool = true, mac: Bool = true, local: Bool = true, key: Bool = true) -> DictationAvailability {
        DictationAvailability(apple: apple, network: network, mac: mac, localModel: local, cloudKey: key)
    }

    @Test func preferredEngineComesFirst() {
        #expect(DictationFallback.order(preferred: .cloud, availability: avail()) == [.cloud, .local, .mac, .apple])
        #expect(DictationFallback.order(preferred: .mac, availability: avail()) == [.mac, .apple])
        #expect(DictationFallback.order(preferred: .local, availability: avail()) == [.local, .mac, .apple])
        #expect(DictationFallback.order(preferred: .apple, availability: avail()) == [.apple, .local])
    }

    @Test func networkLossFallsBackOnDevice() {
        #expect(DictationFallback.order(preferred: .cloud, availability: avail(network: false, mac: false, local: false)) == [.apple])
        #expect(DictationFallback.order(preferred: .mac, availability: avail(mac: false, local: false)) == [.apple])
    }

    @Test func missingKeyOrModelIsSkipped() {
        #expect(DictationFallback.order(preferred: .cloud, availability: avail(local: false, key: false)) == [.mac, .apple])
        #expect(DictationFallback.order(preferred: .local, availability: avail(apple: false, mac: false, local: false)).isEmpty)
    }
}

struct TranscriptTextTests {
    @Test func previewFillsAfterConfirmedText() {
        let preview = [TimedWord(text: "bonjour", start: 0.2, end: 0.6), TimedWord(text: "le", start: 6.1, end: 6.2),
                       TimedWord(text: "monde", start: 6.3, end: 6.8)]
        #expect(TranscriptText.display(confirmed: ["Bonjour."], preview: preview, confirmedUntil: 6.0) == "Bonjour. le monde")
        #expect(TranscriptText.words(preview, from: 0, to: 6.0) == "bonjour")
        #expect(TranscriptText.join(["Hello", ", world", "!"]) == "Hello, world!")
    }

    @Test func removesFillersInBothLanguages() {
        #expect(TranscriptText.removeFillers("Euh, je pense que, euh, c'est bon.", language: .fr) == "Je pense que, c'est bon.")
        #expect(TranscriptText.removeFillers("So um I think uh it works.", language: .en) == "So I think it works.")
        #expect(TranscriptText.removeFillers("Um, ok euh", language: .auto) == "Ok")
        #expect(TranscriptText.removeFillers("The umbrella is here", language: .en) == "The umbrella is here")
    }

    @Test func vocabularyRestoresCasing() {
        let v = ["SwiftUI", "Xcode", "GitHub", "cargo"]
        #expect(TranscriptText.applyVocabulary("open swift ui in x code and push to github", v) == "open SwiftUI in Xcode and push to GitHub")
        #expect(TranscriptText.applyVocabulary("Cargo test", v) == "Cargo test")   // termes en minuscules : casse gardée
        #expect(TranscriptText.applyVocabulary("lance cargo test sur le work space", ["workspace"]) == "lance cargo test sur le workspace")
    }

    /// What a take keeps of the answer of an engine. `live`: the words Apple showed for the same segment.
    private func kept(_ text: String, _ language: DictationLanguage = .en, engine: String = "whisper:large-v3-turbo", live: String = "") -> String {
        TranscriptText.finish(ChunkTranscript(text: text, language: language, engine: engine), live: live, language: language,
                              vocabulary: [], removeFillers: false)
    }

    @Test func dropsWhisperHallucinations() {
        #expect(kept("Sous-titres réalisés par la communauté d'Amara.org", .fr) == "")
        #expect(kept(" Thanks for watching! ") == "")
        #expect(kept("ajoute un test", .fr) == "Ajoute un test")
        #expect(kept("Thank you.", engine: "cloud:openai") == "")
        #expect(kept("Thank you.", live: "so") == "")
    }

    /// #18: Apple invents nothing, and the live words tell when someone really said it.
    @Test func keepsAPhraseThatSomeoneSaid() {
        #expect(kept("Thank you.", engine: "apple") == "Thank you.")
        #expect(kept("Thank you.", live: "thank you") == "Thank you.")
        #expect(TranscriptText.finish("Thank you.", language: .en, vocabulary: [], removeFillers: false) == "Thank you.")
        #expect(TranscriptText.finish(" ... ", language: .en, vocabulary: [], removeFillers: false) == "")
    }
}

struct CloudRequestTests {
    private let wav = WAVCodec.encode([0, 0.1, -0.1])

    private func body(_ r: URLRequest) -> String { String(decoding: r.httpBody ?? Data(), as: UTF8.self) }

    @Test func openAIUsesLanguagesAndKeywords() {
        let r = CloudSpeechRequest.build(provider: .openai, key: "sk-test", wav: wav, language: .fr, vocabulary: ["SwiftUI", "bad<term"])
        #expect(r.url?.absoluteString == "https://api.openai.com/v1/audio/transcriptions")
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        let b = body(r)
        #expect(b.contains("name=\"model\"\r\n\r\ngpt-transcribe\r\n"))
        #expect(b.contains("name=\"languages[]\"\r\n\r\nfr\r\n"))
        #expect(b.contains("name=\"keywords[]\"\r\n\r\nSwiftUI\r\n"))
        #expect(!b.contains("bad<term"))
        #expect(!b.contains("name=\"language\""))
        #expect(b.contains("filename=\"dictation.wav\""))
    }

    @Test func whisperModelsUseLanguageAndPrompt() {
        let r = CloudSpeechRequest.build(provider: .openai, key: "k", wav: wav, language: .en, vocabulary: ["Xcode"], prompt: "Earlier text.", model: "whisper-1")
        let b = body(r)
        #expect(b.contains("name=\"language\"\r\n\r\nen\r\n"))
        #expect(b.contains("Xcode. Earlier text."))
        let g = CloudSpeechRequest.build(provider: .groq, key: "k", wav: wav, language: .auto, vocabulary: [])
        #expect(g.url?.host == "api.groq.com")
        #expect(body(g).contains("whisper-large-v3-turbo") && !body(g).contains("name=\"language\""))
    }

    @Test func deepgramUsesQueryAndRawBody() throws {
        let r = CloudSpeechRequest.build(provider: .deepgram, key: "dg", wav: wav, language: .auto, vocabulary: ["pull request"])
        let q = try #require(URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(q.contains(.init(name: "model", value: "nova-3")))
        #expect(q.contains(.init(name: "language", value: "multi")))
        #expect(q.contains(.init(name: "keyterm", value: "pull request")))
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Token dg")
        #expect(r.httpBody == wav)
    }

    @Test func elevenLabsUsesItsHeaderAndFields() {
        let r = CloudSpeechRequest.build(provider: .elevenlabs, key: "el", wav: wav, language: .en, vocabulary: ["Fondation"])
        #expect(r.value(forHTTPHeaderField: "xi-api-key") == "el" && r.value(forHTTPHeaderField: "Authorization") == nil)
        let b = body(r)
        #expect(b.contains("name=\"model_id\"\r\n\r\nscribe_v3") && b.contains("name=\"language_code\"\r\n\r\nen") && b.contains("name=\"keyterms\""))
    }

    @Test func openRouterSendsAudioAsChatWithZeroRetention() throws {
        let r = CloudSpeechRequest.build(provider: .openrouter, key: "or", wav: wav, language: .fr, vocabulary: ["SwiftUI"])
        #expect(r.url?.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer or")
        let j = try #require(JSONSerialization.jsonObject(with: r.httpBody ?? Data()) as? [String: Any])
        #expect(j["model"] as? String == "google/gemini-2.5-flash")
        let p = try #require(j["provider"] as? [String: Any])
        #expect(p["data_collection"] as? String == "deny" && p["zdr"] as? Bool == true)
        #expect(body(r).contains("SwiftUI") && body(r).contains("input_audio"))
        let o = try CloudSpeechRequest.parse(provider: .openrouter, status: 200, body: Data(#"{"choices":[{"message":{"content":" Salut "}}]}"#.utf8))
        #expect(o.text == "Salut")
    }

    @Test func parsesResponsesAndErrors() throws {
        let o = try CloudSpeechRequest.parse(provider: .openai, status: 200, body: Data(#"{"text":"Bonjour","language":"french"}"#.utf8))
        #expect(o.text == "Bonjour" && o.language == .fr)
        let d = try CloudSpeechRequest.parse(provider: .deepgram, status: 200, body: Data(#"{"results":{"channels":[{"detected_language":"en","alternatives":[{"transcript":"Hi there"}]}]}}"#.utf8))
        #expect(d.text == "Hi there" && d.language == .en)
        #expect(throws: CloudSpeechError.rejectedKey) { try CloudSpeechRequest.parse(provider: .openai, status: 401, body: Data()) }
        #expect(throws: CloudSpeechError.rateLimited) { try CloudSpeechRequest.parse(provider: .groq, status: 429, body: Data()) }
    }

    @Test func environmentRequestCarriesEngineAndContext() throws {
        let c = EnvironmentSpeechClient(baseURL: URL(string: "http://127.0.0.1:7433")!)
        let r = c.request(wav: wav, engine: "cloud", provider: .deepgram, language: .fr, vocabulary: ["SwiftUI"], prompt: "Avant.")
        let q = try #require(URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(r.url?.path == "/api/voice/transcribe")
        #expect(q.contains(.init(name: "engine", value: "cloud")) && q.contains(.init(name: "provider", value: "deepgram")) && q.contains(.init(name: "language", value: "fr")))
        #expect(r.value(forHTTPHeaderField: "X-Fondation-Vocabulary")?.removingPercentEncoding == #"["SwiftUI"]"#)
        #expect(r.value(forHTTPHeaderField: "X-Fondation-Prompt")?.removingPercentEncoding == "Avant.")
        #expect(r.httpBody == wav)
    }
}
