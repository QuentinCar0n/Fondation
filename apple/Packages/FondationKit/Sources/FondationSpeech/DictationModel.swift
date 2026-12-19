import Foundation
import NaturalLanguage

// Modèle de la dictée, partagé par le Mac, l'iPhone et l'assistant `fondation-speech` du démon.
// Pur (aucun accès au micro ni au réseau) : tout ce fichier est testé dans FondationSpeechTests.

/// Langue de la dictée : automatique, français ou anglais.
public enum DictationLanguage: String, CaseIterable, Codable, Sendable {
    case auto, fr, en

    public var label: String {
        switch self {
        case .auto: "Auto"
        case .fr: "Français"
        case .en: "English"
        }
    }

    /// Code ISO 639-1 envoyé aux moteurs qui détectent seuls la langue (nil = laisser détecter).
    public var isoCode: String? { self == .auto ? nil : rawValue }

    /// Locale Apple de la langue (fr-FR, en-US). Nil pour Auto.
    public var localeIdentifier: String? {
        switch self {
        case .auto: nil
        case .fr: "fr-FR"
        case .en: "en-US"
        }
    }

    /// Langue explicite pour un moteur qui en exige une (Apple). Auto prend la langue de la dernière
    /// dictée réussie, puis la première langue préférée de l'appareil qui soit le français ou l'anglais,
    /// et l'anglais sinon.
    public static func resolve(_ choice: DictationLanguage, lastDetected: DictationLanguage? = nil,
                               preferred: [String] = Locale.preferredLanguages) -> DictationLanguage {
        if choice != .auto { return choice }
        if let lastDetected, lastDetected != .auto { return lastDetected }
        for id in preferred {
            let code = id.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
            if code == "fr" { return .fr }
            if code == "en" { return .en }
        }
        return .en
    }

    /// Langue d'un texte reconnu, limitée au français et à l'anglais (nil si le texte est trop court).
    public static func detect(_ text: String) -> DictationLanguage? {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard words.count >= 2 else { return nil }
        let r = NLLanguageRecognizer()
        r.languageConstraints = [.french, .english]
        r.processString(text)
        let h = r.languageHypotheses(withMaximum: 2)
        let fr = h[.french] ?? 0, en = h[.english] ?? 0
        if max(fr, en) < 0.6 { return nil }
        return fr > en ? .fr : .en
    }

    /// Probabilité que `text` soit dans cette langue (sert à départager deux transcriptions Apple en Auto).
    public func likelihood(of text: String) -> Double {
        guard self != .auto, !text.isEmpty else { return 0 }
        let r = NLLanguageRecognizer()
        r.languageConstraints = [.french, .english]
        r.processString(text)
        let h = r.languageHypotheses(withMaximum: 2)
        return h[self == .fr ? .french : .english] ?? 0
    }
}

/// Moteurs de dictée que l'utilisateur peut choisir.
public enum DictationEngineKind: String, CaseIterable, Codable, Sendable {
    /// Apple sur cet appareil (SpeechAnalyzer sur iOS/macOS 26, sinon SFSpeechRecognizer local).
    case apple
    /// Le Mac via le démon (iPhone) : Whisper local du Mac, ou Apple sur le Mac.
    case mac
    /// Service cloud avec la clé de l'utilisateur.
    case cloud
    /// Modèle Whisper téléchargé sur le Mac (côté Mac : le démon local).
    case local

    public var label: String {
        switch self {
        case .apple: "Apple on this device"
        case .mac: "Mac"
        case .cloud: "Cloud provider"
        case .local: "Local model"
        }
    }
}

/// Ce qui est disponible au moment de démarrer ou de transcrire un segment.
public struct DictationAvailability: Equatable, Sendable {
    public var apple: Bool
    public var network: Bool
    /// Le démon (Mac) répond.
    public var mac: Bool
    /// Un modèle Whisper est installé sur le Mac et le démon répond.
    public var localModel: Bool
    /// Une clé cloud est utilisable (trousseau de l'appareil, ou coffre du démon si `mac`).
    public var cloudKey: Bool

    public init(apple: Bool, network: Bool, mac: Bool, localModel: Bool, cloudKey: Bool) {
        self.apple = apple; self.network = network; self.mac = mac; self.localModel = localModel; self.cloudKey = cloudKey
    }
}

public enum DictationFallback {
    /// Ordre d'essai des moteurs : le moteur choisi d'abord, puis les replis, sans les moteurs
    /// indisponibles. Apple sur l'appareil reste le dernier recours (hors ligne, sans clé).
    /// Sur iPhone, `local` désigne aussi le Whisper du Mac (passe par le démon comme `mac`).
    public static func order(preferred: DictationEngineKind, availability a: DictationAvailability) -> [DictationEngineKind] {
        let candidates: [DictationEngineKind]
        switch preferred {
        case .apple: candidates = [.apple, .local]
        case .mac: candidates = [.mac, .apple]
        case .cloud: candidates = [.cloud, .local, .mac, .apple]
        case .local: candidates = [.local, .mac, .apple]
        }
        var seen = Set<DictationEngineKind>()
        return candidates.filter { usable($0, a) && seen.insert($0).inserted }
    }

    public static func usable(_ e: DictationEngineKind, _ a: DictationAvailability) -> Bool {
        switch e {
        case .apple: a.apple
        case .mac: a.mac
        case .local: a.localModel
        case .cloud: a.network && a.cloudKey
        }
    }
}

/// Réglages d'une dictée.
public struct DictationSettings: Equatable, Sendable {
    public var engine: DictationEngineKind
    public var language: DictationLanguage
    /// Termes à reconnaître tels quels (noms de projets, termes de code).
    public var vocabulary: [String]
    public var removeFillers: Bool
    public var cloudProvider: CloudSpeechProvider
    /// Identifiant de modèle cloud ; vide = modèle par défaut du fournisseur.
    public var cloudModel: String
    /// Moteur du Mac quand `engine == .mac` : "whisper" ou "apple".
    public var macEngine: String
    /// Settings > Voice > Silence filtering (Mac; on by default and on iPhone): segments with only
    /// silence are not sent to the engines that transcribe segments. Off sends every segment.
    public var skipSilence: Bool

    public init(engine: DictationEngineKind = .apple, language: DictationLanguage = .auto, vocabulary: [String] = [],
                removeFillers: Bool = false, cloudProvider: CloudSpeechProvider = .openai, cloudModel: String = "",
                macEngine: String = "whisper", skipSilence: Bool = true) {
        self.engine = engine; self.language = language; self.vocabulary = vocabulary; self.removeFillers = removeFillers
        self.cloudProvider = cloudProvider; self.cloudModel = cloudModel; self.macEngine = macEngine
        self.skipSilence = skipSilence
    }

    /// Whether a segment goes to the engines.
    public func sends(_ chunk: AudioChunk) -> Bool { chunk.hasSpeech || !skipSilence }

    /// Lecture des réglages enregistrés (clés partagées Mac / iPhone, voir `DictationPrefs`).
    public static func load(_ d: UserDefaults = .standard) -> DictationSettings {
        DictationSettings(
            engine: DictationEngineKind(rawValue: d.string(forKey: DictationPrefs.engine) ?? "") ?? .apple,
            language: DictationLanguage(rawValue: d.string(forKey: DictationPrefs.language) ?? "") ?? .auto,
            vocabulary: DictationPrefs.vocabulary(d),
            removeFillers: d.bool(forKey: DictationPrefs.removeFillers),
            cloudProvider: CloudSpeechProvider(rawValue: d.string(forKey: DictationPrefs.cloudProvider) ?? "") ?? .openai,
            cloudModel: d.string(forKey: DictationPrefs.cloudModel) ?? "",
            macEngine: d.string(forKey: DictationPrefs.macEngine) ?? "whisper",
            skipSilence: d.object(forKey: DictationPrefs.silenceFiltering) as? Bool ?? true)
    }
}

/// Clés UserDefaults de la dictée (mêmes clés sur Mac et iPhone).
public enum DictationPrefs {
    public static let engine = "dictation.engine"              // DictationEngineKind
    public static let language = "dictation.language"          // DictationLanguage
    public static let vocabulary = "dictation.vocabulary"      // termes séparés par des virgules ou des retours
    public static let removeFillers = "dictation.removeFillers"
    public static let cloudProvider = "dictation.cloudProvider"
    public static let cloudModel = "dictation.cloudModel"
    public static let macEngine = "dictation.macEngine"         // "whisper" | "apple"
    public static let silenceFiltering = "pref.voice.silenceFiltering" // Bool, Mac Settings > Voice
    public static let lastDetected = "dictation.lastDetected"   // DictationLanguage de la dernière dictée
    public static let diagnostics = "dictation.diagnostics"     // Bool : ligne de diagnostic par prise (console)
    public static let lastLatencyMs = "dictation.lastLatencyMs"
    public static let lastEngine = "dictation.lastEngine"

    public static func vocabulary(_ d: UserDefaults = .standard) -> [String] {
        parseVocabulary(d.string(forKey: vocabulary) ?? "")
    }

    /// Termes uniques (sans tenir compte de la casse), 100 au plus, 50 caractères au plus chacun.
    public static func parseVocabulary(_ raw: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for part in raw.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == ";" }) {
            let t = part.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !t.isEmpty, t.count <= 50, seen.insert(t.lowercased()).inserted else { continue }
            out.append(t)
            if out.count == 100 { break }
        }
        return out
    }
}

/// Termes techniques toujours proposés aux moteurs, en plus du vocabulaire de l'utilisateur.
public enum DictationBuiltinVocabulary {
    public static let terms: [String] = [
        "SwiftUI", "Xcode", "Rust", "cargo", "GitHub", "pull request", "commit", "TypeScript", "JSON", "API",
        "iOS", "macOS", "daemon", "Keychain", "workspace", "refactor", "async", "await",
    ]

    /// Vocabulaire de l'utilisateur d'abord, puis les termes intégrés, sans doublon, `limit` au plus.
    public static func merged(_ user: [String], limit: Int = 100) -> [String] {
        var seen = Set<String>()
        return (user + terms).filter { seen.insert($0.lowercased()).inserted }.prefix(limit).map { $0 }
    }
}
