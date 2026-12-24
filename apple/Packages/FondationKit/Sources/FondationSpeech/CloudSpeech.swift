import Foundation
import Security

/// Fournisseurs cloud de transcription, avec la clé de l'utilisateur.
public enum CloudSpeechProvider: String, CaseIterable, Codable, Sendable {
    case openai, groq, deepgram, elevenlabs, xai, openrouter

    public var label: String {
        switch self {
        case .openai: "OpenAI"
        case .groq: "Groq (Whisper)"
        case .deepgram: "Deepgram"
        case .elevenlabs: "ElevenLabs Scribe"
        case .xai: "Grok Voice"
        case .openrouter: "OpenRouter"
        }
    }

    /// Modèle par défaut (décembre 2026). Modifiable dans les réglages.
    public var defaultModel: String {
        switch self {
        case .openai: "gpt-transcribe"
        case .groq: "whisper-large-v3-turbo"
        case .deepgram: "nova-3"
        case .elevenlabs: "scribe_v3"
        case .xai: "grok-voice-transcribe-2.0"
        case .openrouter: "google/gemini-2.5-flash"
        }
    }

    /// Nom de la clé dans le coffre du démon (`com.ultra.fondation.vault`).
    public var vaultName: String { "SPEECH_\(rawValue.uppercased())_API_KEY" }
}

public enum CloudSpeechError: Error, Equatable, Sendable {
    case missingKey, rejectedKey, rateLimited, unavailable(Int), badResponse

    /// Nobody answered, or the Mac answers for a provider that it can't reach (502, 503, 504). A refused key or a
    /// server error is not a lost connection.
    var isLostConnection: Bool {
        guard case .unavailable(let code) = self else { return false }
        return [0, 502, 503, 504].contains(code)
    }
}

/// Construction des requêtes et lecture des réponses. Aucune clé n'est journalisée.
public enum CloudSpeechRequest {
    public static func build(provider: CloudSpeechProvider, key: String, wav: Data, language: DictationLanguage,
                             vocabulary: [String], prompt: String = "", model: String = "") -> URLRequest {
        let model = model.trimmingCharacters(in: .whitespaces).isEmpty ? provider.defaultModel : model
        let terms = vocabulary.filter { !$0.contains(where: { "<>\r\n".contains($0) }) }
        switch provider {
        case .openrouter:
            // OpenRouter : complétion avec entrée audio, rétention nulle demandée (même corps que fondationd).
            var instruction = "Transcribe this audio exactly as spoken. Reply with the transcript only, no commentary."
            if let iso = language.isoCode { instruction += " The language is \(iso)." }
            if !terms.isEmpty { instruction += " Spell these terms this way: \(terms.prefix(40).joined(separator: ", "))." }
            let body: [String: Any] = [
                "model": model, "temperature": 0,
                "provider": ["data_collection": "deny", "zdr": true],
                "messages": [["role": "user", "content": [
                    ["type": "text", "text": instruction],
                    ["type": "input_audio", "input_audio": ["data": wav.base64EncodedString(), "format": "wav"]],
                ]]],
            ]
            var r = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!)
            r.httpMethod = "POST"
            r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.setValue("Fondation", forHTTPHeaderField: "X-Title")
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
            r.timeoutInterval = 90
            return r
        case .deepgram:
            var c = URLComponents(string: "https://api.deepgram.com/v1/listen")!
            var q: [URLQueryItem] = [
                .init(name: "model", value: model), .init(name: "smart_format", value: "true"),
                .init(name: "punctuate", value: "true"), .init(name: "language", value: language.isoCode ?? "multi"),
            ]
            if model.hasPrefix("nova-3") { q += terms.prefix(50).map { .init(name: "keyterm", value: $0) } }
            else { q += terms.prefix(50).map { .init(name: "keywords", value: $0) } }
            c.queryItems = q
            var r = URLRequest(url: c.url!)
            r.httpMethod = "POST"
            r.setValue("Token \(key)", forHTTPHeaderField: "Authorization")
            r.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
            r.httpBody = wav
            r.timeoutInterval = 60
            return r
        case .openai, .groq, .xai, .elevenlabs:
            var form = MultipartForm()
            let url: String
            switch provider {
            case .openai:
                url = "https://api.openai.com/v1/audio/transcriptions"
                form.field("model", model)
                if model.hasPrefix("gpt-transcribe") {
                    if let iso = language.isoCode { form.field("languages[]", iso) }
                    for t in terms.prefix(100) { form.field("keywords[]", t) }
                } else if let iso = language.isoCode { form.field("language", iso) }
                if !prompt.isEmpty || !model.hasPrefix("gpt-transcribe") {
                    let p = promptText(prompt: prompt, vocabulary: terms)
                    if !p.isEmpty { form.field("prompt", p) }
                }
                form.field("response_format", "json")
            case .groq:
                url = "https://api.groq.com/openai/v1/audio/transcriptions"
                form.field("model", model)
                if let iso = language.isoCode { form.field("language", iso) }
                let p = promptText(prompt: prompt, vocabulary: terms)
                if !p.isEmpty { form.field("prompt", p) }
                form.field("response_format", "verbose_json")
            case .xai:
                url = "https://api.x.ai/v1/stt"
                form.field("model", model)
                if let iso = language.isoCode { form.field("language", iso); form.field("format", "true") }
                for t in terms.prefix(100) { form.field("keyterm", t) }
            default:
                url = "https://api.elevenlabs.io/v1/speech-to-text"
                form.field("model_id", model)
                if let iso = language.isoCode { form.field("language_code", iso) }
                for t in terms.prefix(100) where t.count <= 50 && t.split(separator: " ").count <= 5 { form.field("keyterms", t) }
                form.field("tag_audio_events", "false")
            }
            form.file("file", filename: "dictation.wav", type: "audio/wav", data: wav)
            var r = URLRequest(url: URL(string: url)!)
            r.httpMethod = "POST"
            if provider == .elevenlabs { r.setValue(key, forHTTPHeaderField: "xi-api-key") }
            else { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            r.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
            r.httpBody = form.finish()
            r.timeoutInterval = 60
            return r
        }
    }

    /// Invite Whisper : texte précédent (continuité entre segments) et vocabulaire, 800 caractères au plus.
    public static func promptText(prompt: String, vocabulary: [String]) -> String {
        var parts: [String] = []
        if !vocabulary.isEmpty { parts.append(vocabulary.prefix(40).joined(separator: ", ") + ".") }
        let tail = String(prompt.suffix(400)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { parts.append(tail) }
        return String(parts.joined(separator: " ").suffix(800))
    }

    /// Texte et langue de la réponse.
    public static func parse(provider: CloudSpeechProvider, status: Int, body: Data) throws -> (text: String, language: DictationLanguage?) {
        switch status {
        case 200..<300: break
        case 401, 402, 403: throw CloudSpeechError.rejectedKey
        case 429: throw CloudSpeechError.rateLimited
        default: throw CloudSpeechError.unavailable(status)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw CloudSpeechError.badResponse }
        var text: String?
        var lang: String?
        if provider == .openrouter {
            let msg = ((obj["choices"] as? [[String: Any]])?.first)?["message"] as? [String: Any]
            text = (msg?["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if provider == .deepgram {
            let ch = ((obj["results"] as? [String: Any])?["channels"] as? [[String: Any]])?.first
            text = ((ch?["alternatives"] as? [[String: Any]])?.first)?["transcript"] as? String
            lang = ch?["detected_language"] as? String
                ?? (((ch?["alternatives"] as? [[String: Any]])?.first)?["languages"] as? [String])?.first
        } else {
            text = obj["text"] as? String
            lang = obj["language"] as? String ?? obj["language_code"] as? String ?? (obj["languages"] as? [String])?.first
        }
        guard let text else { throw CloudSpeechError.badResponse }
        return (text, lang.flatMap(languageFromCode))
    }

    static func languageFromCode(_ code: String) -> DictationLanguage? {
        let c = code.lowercased()
        if c.hasPrefix("fr") || c == "french" || c == "fra" { return .fr }
        if c.hasPrefix("en") || c == "english" || c == "eng" { return .en }
        return nil
    }
}

/// Corps multipart/form-data.
public struct MultipartForm {
    public let boundary = "fondation-\(UUID().uuidString)"
    private var body = Data()
    public init() {}
    public var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    public mutating func field(_ name: String, _ value: String) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
    }

    public mutating func file(_ name: String, filename: String, type: String, data: Data) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: \(type)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n".utf8))
    }

    public func finish() -> Data { body + Data("--\(boundary)--\r\n".utf8) }
}

/// Clés cloud de cet appareil, dans le trousseau (jamais dans UserDefaults ni dans les journaux).
public enum CloudSpeechKeychain {
    static let service = "com.ultra.fondation.speech"

    public static func key(_ p: CloudSpeechProvider) -> String? {
        var q = base(p)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
              let s = String(data: d, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    public static func hasKey(_ p: CloudSpeechProvider) -> Bool { key(p) != nil }

    @discardableResult
    public static func setKey(_ value: String?, for p: CloudSpeechProvider) -> Bool {
        SecItemDelete(base(p) as CFDictionary)
        guard let value, !value.isEmpty else { return true }
        var q = base(p)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    private static func base(_ p: CloudSpeechProvider) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: p.rawValue]
    }
}
