import Foundation
import Testing
@testable import FondationKit

// Lecture à voix haute hébergée : la requête est construite sans réseau, aucun appel réel.
struct HostedSpeechTests {
    @Test func requestCarriesKeyModelVoiceAndClampedSpeed() throws {
        let req = HostedSpeech.request(text: "Hello", apiKey: "sk-test", model: "tts-1", voice: "nova", speed: 9)
        #expect(req.httpMethod == "POST")
        #expect(req.url?.absoluteString == "https://api.openai.com/v1/audio/speech")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        let body = try #require(req.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(body["model"] as? String == "tts-1")
        #expect(body["voice"] as? String == "nova")
        #expect(body["input"] as? String == "Hello")
        #expect(body["response_format"] as? String == "mp3")
        #expect(body["speed"] as? Double == 4)
    }

    @Test func emptyChoicesFallBackToDefaults() throws {
        let req = HostedSpeech.request(text: "x", apiKey: "k", model: "", voice: nil, speed: 0.1)
        let body = try #require(req.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(body["model"] as? String == HostedSpeech.defaultModel)
        #expect(body["voice"] as? String == HostedSpeech.defaultVoice)
        #expect(body["speed"] as? Double == 0.25)
    }

    @Test func providerErrorMessageIsReadFromTheBody() {
        let data = Data(#"{"error":{"message":"Incorrect API key provided"}}"#.utf8)
        #expect(HostedSpeech.errorMessage(data) == "Incorrect API key provided")
        #expect(HostedSpeech.errorMessage(Data("plain".utf8)) == "plain")
        #expect(HostedSpeech.Failure.missingKey.errorDescription == "This environment has no OpenAI API key. Add one with the key button.")
    }
}
