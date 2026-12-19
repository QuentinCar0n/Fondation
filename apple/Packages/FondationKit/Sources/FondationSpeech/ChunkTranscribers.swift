import FondationHTTP
import Foundation

/// Résultat d'un segment.
public struct ChunkTranscript: Equatable, Sendable {
    public var text: String
    public var language: DictationLanguage?
    /// Moteur qui a vraiment transcrit (« whisper:large-v3-turbo », « apple », « cloud:openai »).
    public var engine: String
    public init(text: String, language: DictationLanguage?, engine: String) { self.text = text; self.language = language; self.engine = engine }
}

/// Moteur qui transcrit un segment WAV 16 kHz.
public protocol ChunkTranscriber: Sendable {
    var kind: DictationEngineKind { get }
    func transcribe(wav: Data, language: DictationLanguage, vocabulary: [String], prompt: String) async throws -> ChunkTranscript
}

/// Cloud, appel direct depuis l'appareil avec la clé de son trousseau.
public struct DirectCloudTranscriber: ChunkTranscriber {
    public let provider: CloudSpeechProvider
    public let model: String
    let key: String
    public var kind: DictationEngineKind { .cloud }

    public init(provider: CloudSpeechProvider, model: String, key: String) { self.provider = provider; self.model = model; self.key = key }

    public func transcribe(wav: Data, language: DictationLanguage, vocabulary: [String], prompt: String) async throws -> ChunkTranscript {
        let req = CloudSpeechRequest.build(provider: provider, key: key, wav: wav, language: language, vocabulary: vocabulary, prompt: prompt, model: model)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let r = try CloudSpeechRequest.parse(provider: provider, status: (resp as? HTTPURLResponse)?.statusCode ?? 0, body: data)
        return ChunkTranscript(text: r.text, language: r.language, engine: "cloud:\(provider.rawValue)")
    }
}

/// État de la voix du Mac (`GET /api/voice/status`).
public struct EnvironmentVoiceStatus: Decodable, Equatable, Sendable {
    public struct Apple: Decodable, Equatable, Sendable { public var available: Bool; public var locales: [String]? }
    public struct Whisper: Decodable, Equatable, Sendable { public var model: String?; public var modelName: String? }
    public var helper: Bool
    public var apple: Apple
    public var whisper: Whisper
    /// Fournisseurs dont la clé est dans le coffre du démon.
    public var cloud: [String: Bool]
    /// Coffre du démon disponible (absent sur un démon plus ancien).
    public var vault: Bool?
    /// "loaded" | "unloaded" | "busy" : état mémoire du modèle local.
    public var modelLoadState: String?
    /// Délai d'inactivité avant déchargement du modèle (secondes, 0 = immédiat).
    public var modelUnloadTimeoutSecs: Int?

    public var localModel: Bool { whisper.model != nil && helper }
}

/// Transcription par le démon (Mac) : Whisper local, Apple sur le Mac, ou cloud avec la clé du coffre.
public struct EnvironmentSpeechClient: Sendable {
    public let baseURL: URL
    public init(baseURL: URL) { self.baseURL = baseURL }

    public func status(timeout: TimeInterval = 2) async -> EnvironmentVoiceStatus? {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/voice/status"))
        req.timeoutInterval = timeout
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(EnvironmentVoiceStatus.self, from: data)
    }

    /// Préchauffe le modèle Whisper du Mac (sans attendre).
    public func prepare() async {
        var r = URLRequest(url: baseURL.appendingPathComponent("api/voice/prepare"))
        r.httpMethod = "POST"
        r.timeoutInterval = 3
        _ = try? await DaemonClient.shared.data(for: r)
    }

    public func request(wav: Data, engine: String, provider: CloudSpeechProvider? = nil, model: String = "",
                        language: DictationLanguage, vocabulary: [String], prompt: String) -> URLRequest {
        var c = URLComponents(url: baseURL.appendingPathComponent("api/voice/transcribe"), resolvingAgainstBaseURL: false)!
        var q: [URLQueryItem] = [.init(name: "engine", value: engine), .init(name: "language", value: language.rawValue)]
        if let provider { q.append(.init(name: "provider", value: provider.rawValue)) }
        if !model.isEmpty { q.append(.init(name: "model", value: model)) }
        c.queryItems = q
        var r = URLRequest(url: c.url!)
        r.httpMethod = "POST"
        r.timeoutInterval = 90
        r.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        // Vocabulaire et contexte en en-têtes JSON (évite les URL trop longues).
        if let v = try? JSONSerialization.data(withJSONObject: Array(vocabulary.prefix(100))), let s = String(data: v, encoding: .utf8) {
            r.setValue(s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "", forHTTPHeaderField: "X-Fondation-Vocabulary")
        }
        let p = String(prompt.suffix(400))
        if !p.isEmpty { r.setValue(p.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "", forHTTPHeaderField: "X-Fondation-Prompt") }
        r.httpBody = wav
        return r
    }

    public func transcribe(wav: Data, engine: String, provider: CloudSpeechProvider? = nil, model: String = "",
                           language: DictationLanguage, vocabulary: [String], prompt: String) async throws -> ChunkTranscript {
        let req = request(wav: wav, engine: engine, provider: provider, model: model, language: language, vocabulary: vocabulary, prompt: prompt)
        let (data, resp) = try await DaemonClient.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            if code == 401 || code == 403 { throw CloudSpeechError.rejectedKey }
            if code == 412 { throw CloudSpeechError.missingKey }
            throw CloudSpeechError.unavailable(code)
        }
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any], let text = o["text"] as? String else {
            throw CloudSpeechError.badResponse
        }
        return ChunkTranscript(text: text, language: (o["language"] as? String).flatMap(CloudSpeechRequest.languageFromCode),
                               engine: o["engine"] as? String ?? engine)
    }

    /// Enregistre (ou efface, valeur vide) la clé d'un fournisseur dans le coffre du démon.
    public func setVaultKey(_ key: String, for p: CloudSpeechProvider) async -> Bool {
        var r = URLRequest(url: baseURL.appendingPathComponent("api/voice/cloud/\(p.rawValue)/key"))
        r.httpMethod = key.isEmpty ? "DELETE" : "PUT"
        r.timeoutInterval = 10
        if !key.isEmpty {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try? JSONSerialization.data(withJSONObject: ["key": key])
        }
        guard let (_, resp) = try? await DaemonClient.shared.data(for: r) else { return false }
        return (200..<300).contains((resp as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

/// Segment transcrit par le démon avec un moteur donné.
public struct EnvironmentTranscriber: ChunkTranscriber {
    public let client: EnvironmentSpeechClient
    public let kind: DictationEngineKind
    let engine: String
    let provider: CloudSpeechProvider?
    let model: String

    /// `.local` et `.mac` (moteur du Mac « whisper » ou « apple ») ; `.cloud` avec la clé du coffre.
    public init(client: EnvironmentSpeechClient, kind: DictationEngineKind, macEngine: String = "whisper",
                provider: CloudSpeechProvider? = nil, model: String = "") {
        self.client = client; self.kind = kind; self.provider = provider; self.model = model
        switch kind {
        case .cloud: engine = "cloud"
        case .local: engine = "whisper"
        default: engine = macEngine
        }
    }

    public func transcribe(wav: Data, language: DictationLanguage, vocabulary: [String], prompt: String) async throws -> ChunkTranscript {
        try await client.transcribe(wav: wav, engine: engine, provider: provider, model: model, language: language, vocabulary: vocabulary, prompt: prompt)
    }
}

/// Apple sur l'appareil, à partir du WAV du segment (repli hors ligne quand l'aperçu en direct manque).
public struct AppleFileTranscriber: ChunkTranscriber {
    public var kind: DictationEngineKind { .apple }
    public init() {}

    public func transcribe(wav: Data, language: DictationLanguage, vocabulary: [String], prompt: String) async throws -> ChunkTranscript {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fondation-dictation-\(UUID().uuidString).wav")
        try wav.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let r = try await AppleSpeech.transcribeFile(url, language: language, vocabulary: vocabulary)
        return ChunkTranscript(text: r.text, language: r.language, engine: "apple")
    }
}
