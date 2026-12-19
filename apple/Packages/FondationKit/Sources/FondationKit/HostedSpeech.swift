import Foundation

/// Lecture à voix haute hébergée (T3 Settings > Voice > Read aloud, fournisseur cloud) :
/// le texte de la réponse part chez le fournisseur choisi avec la clé de l'utilisateur, l'audio
/// revient en MP3 et `VoiceController` le joue. La clé reste au trousseau (`KeychainVault`).
public enum HostedSpeech {
    /// `pref.voice.readAloud` : "off" | "system" | "openai".
    public static let providerKey = "pref.voice.readAloud"
    public static let modelKey = "pref.readAloud.hostedModel"
    public static let voiceKey = "pref.readAloud.hostedVoice"
    /// Entrée du trousseau de la clé OpenAI de lecture à voix haute.
    public static let keychainKey = "readAloud.openai.apiKey"

    /// Modèles de synthèse d'OpenAI (`/v1/audio/speech`).
    public static let models: [(id: String, label: String)] = [
        ("gpt-4o-mini-tts", "GPT-4o mini TTS"), ("tts-1", "TTS 1"), ("tts-1-hd", "TTS 1 HD"),
    ]
    public static let defaultModel = "gpt-4o-mini-tts"
    public static let voices = ["alloy", "ash", "ballad", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer"]
    public static let defaultVoice = "alloy"

    public static var isSelected: Bool { UserDefaults.standard.string(forKey: providerKey) == "openai" }

    public static func apiKey() -> String? {
        let k = KeychainVault.load(key: keychainKey) ?? ""
        return k.isEmpty ? nil : k
    }

    /// Requête de synthèse. `speed` borné à 0,25…4 comme l'API.
    public static func request(text: String, apiKey: String, model: String? = nil, voice: String? = nil, speed: Double = 1,
                               endpoint: URL = URL(string: "https://api.openai.com/v1/audio/speech")!) -> URLRequest {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let m = (model?.isEmpty == false ? model! : defaultModel)
        let v = (voice?.isEmpty == false ? voice! : defaultVoice)
        let body: [String: Any] = [
            "model": m, "voice": v, "input": text, "response_format": "mp3",
            "speed": min(4, max(0.25, speed)),
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return req
    }

    public enum Failure: Error, LocalizedError, Equatable {
        case missingKey
        case rejected(Int, String)
        case network(String)
        public var errorDescription: String? {
            switch self {
            case .missingKey: "This environment has no OpenAI API key. Add one with the key button."
            case .rejected(let code, let msg): msg.isEmpty ? "OpenAI refused the request (\(code))." : msg
            case .network(let m): m
            }
        }
    }

    /// Message d'erreur d'OpenAI (`{"error":{"message":…}}`), sinon le corps brut tronqué.
    public static func errorMessage(_ data: Data) -> String {
        if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let e = o["error"] as? [String: Any], let m = e["message"] as? String { return m }
        return String(String(data: data, encoding: .utf8)?.prefix(200) ?? "")
    }

    /// Audio MP3 du texte. `session` injectable pour les tests.
    public static func synthesize(_ text: String, speed: Double, session: URLSession = .shared) async throws -> Data {
        guard let key = apiKey() else { throw Failure.missingKey }
        let d = UserDefaults.standard
        let req = request(text: text, apiKey: key, model: d.string(forKey: modelKey), voice: d.string(forKey: voiceKey), speed: speed)
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else { throw Failure.rejected(code, errorMessage(data)) }
            return data
        } catch let f as Failure { throw f } catch { throw Failure.network(error.localizedDescription) }
    }
}
