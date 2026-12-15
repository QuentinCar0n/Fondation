import Foundation
import FondationSpeech
import whisper

// fondation-speech : transcription locale pour fondationd (même rôle que t3-apple-speech dans T3,
// plus Whisper). Entrée : WAV PCM 16 bits. Sortie : JSON sur stdout. Rien de sensible n'est écrit.
//
//   fondation-speech status
//   fondation-speech install <fr|en>
//   fondation-speech apple <wav> <auto|fr|en> [vocabulaire séparé par des virgules]
//   fondation-speech whisper <modèle.bin> <wav> <auto|fr|en> [invite]
//   fondation-speech serve        requêtes JSON, une par ligne, sur stdin ; réponses une par ligne
//
// Codes de sortie (commandes simples) : 0 succès, 2 langue non prise en charge, 3 indisponible, 1 échec.

setvbuf(stdout, nil, _IOLBF, 0)
// Journaux whisper.cpp / ggml coupés : stdout ne porte que les réponses JSON.
whisper_log_set({ _, _, _ in }, nil)

func emit(_ obj: [String: Any]) {
    if let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) { print(s) }
}

// ── Whisper ──

final class WhisperEngine: @unchecked Sendable {
    private var ctx: OpaquePointer?
    private var modelPath = ""

    deinit { if let ctx { whisper_free(ctx) } }

    func load(_ path: String) throws {
        if ctx != nil && path == modelPath { return }
        if let ctx { whisper_free(ctx); self.ctx = nil }
        var cp = whisper_context_default_params()
        cp.use_gpu = true
        cp.flash_attn = true
        guard FileManager.default.fileExists(atPath: path), let c = whisper_init_from_file_with_params(path, cp) else {
            throw NSError(domain: "whisper", code: 3, userInfo: [NSLocalizedDescriptionKey: "model not loaded"])
        }
        ctx = c
        modelPath = path
    }

    func unload() { if let ctx { whisper_free(ctx) }; ctx = nil; modelPath = "" }

    func transcribe(_ samples: [Float], language: DictationLanguage, prompt: String) throws -> (String, String?) {
        guard let ctx else { throw NSError(domain: "whisper", code: 3) }
        var p = whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH)
        p.beam_search.beam_size = 5
        p.n_threads = Int32(max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))
        p.translate = false
        p.no_timestamps = true
        p.single_segment = false
        p.print_progress = false
        p.print_realtime = false
        p.print_special = false
        p.print_timestamps = false
        p.suppress_blank = true
        p.suppress_nst = true
        p.no_context = true
        let lang = strdup(language.isoCode ?? "auto")
        let initial = prompt.isEmpty ? nil : strdup(String(prompt.suffix(600)))
        defer { free(lang); free(initial) }
        p.language = UnsafePointer(lang)
        p.detect_language = false
        p.initial_prompt = UnsafePointer(initial)
        let rc = samples.withUnsafeBufferPointer { whisper_full(ctx, p, $0.baseAddress, Int32($0.count)) }
        guard rc == 0 else { throw NSError(domain: "whisper", code: 1) }
        var parts: [String] = []
        for i in 0..<whisper_full_n_segments(ctx) {
            if let t = whisper_full_get_segment_text(ctx, i) { parts.append(String(cString: t)) }
        }
        let id = whisper_full_lang_id(ctx)
        let detected = id >= 0 ? whisper_lang_str(id).map { String(cString: $0) } : nil
        return (TranscriptText.join(parts), detected)
    }
}

func loadWAV(_ path: String) throws -> [Float] {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard let d = WAVCodec.decode(data) else { throw NSError(domain: "wav", code: 1, userInfo: [NSLocalizedDescriptionKey: "not a 16-bit PCM WAV"]) }
    return WAVCodec.resample(d.samples, from: d.sampleRate)
}

func appleStatus() async -> [String: Any] {
    var installed: [String] = []
    var downloadable: [String] = []
    for l in [DictationLanguage.fr, .en] {
        switch await AppleSpeech.assetState(l) {
        case .installed: installed.append(l.rawValue)
        case .downloadable: downloadable.append(l.rawValue)
        case .unsupported: break
        }
    }
    return ["available": !installed.isEmpty || !downloadable.isEmpty, "modern": AppleSpeech.modernAvailable,
            "locales": installed, "downloadable": downloadable]
}

nonisolated(unsafe) let whisperEngine = WhisperEngine()

@MainActor func handle(_ req: [String: Any]) async -> [String: Any] {
    let started = Date()
    let id = req["id"] ?? NSNull()
    let language = DictationLanguage(rawValue: req["language"] as? String ?? "auto") ?? .auto
    let vocabulary = req["vocabulary"] as? [String] ?? []
    let prompt = req["prompt"] as? String ?? ""
    do {
        switch req["engine"] as? String ?? "" {
        case "whisper":
            guard let model = req["model"] as? String, let wav = req["wav"] as? String else { throw NSError(domain: "req", code: 1) }
            try whisperEngine.load(model)
            let samples = try loadWAV(wav)
            let fullPrompt = CloudSpeechRequest.promptText(prompt: prompt, vocabulary: vocabulary)
            let (text, lang) = try whisperEngine.transcribe(samples, language: language, prompt: fullPrompt)
            return ["id": id, "ok": true, "text": text, "language": lang ?? language.rawValue,
                    "ms": Int(Date().timeIntervalSince(started) * 1000)]
        case "apple":
            guard let wav = req["wav"] as? String else { throw NSError(domain: "req", code: 1) }
            let r = try await AppleSpeech.transcribeFile(URL(fileURLWithPath: wav), language: language, vocabulary: vocabulary)
            return ["id": id, "ok": true, "text": r.text, "language": r.language.rawValue,
                    "ms": Int(Date().timeIntervalSince(started) * 1000)]
        case "load":
            // Préchauffage : charge le modèle (et compile les shaders Metal) pendant que l'on parle.
            guard let model = req["model"] as? String else { throw NSError(domain: "req", code: 1) }
            try whisperEngine.load(model)
            _ = try whisperEngine.transcribe([Float](repeating: 0, count: 8_000), language: .en, prompt: "")
            return ["id": id, "ok": true, "ms": Int(Date().timeIntervalSince(started) * 1000)]
        case "unload":
            whisperEngine.unload()
            return ["id": id, "ok": true]
        case "status":
            return ["id": id, "ok": true, "apple": await appleStatus()]
        default:
            return ["id": id, "ok": false, "error": "unknown engine"]
        }
    } catch {
        return ["id": id, "ok": false, "error": (error as NSError).domain, "code": (error as NSError).code]
    }
}

let args = CommandLine.arguments
let command = args.count > 1 ? args[1] : ""

switch command {
case "status":
    emit(await appleStatus())
case "install":
    let l = DictationLanguage(rawValue: args.count > 2 ? args[2] : "") ?? .en
    do { try await AppleSpeech.install(l); emit(["ok": true]) } catch { emit(["ok": false]); exit(3) }
case "apple", "whisper":
    var req: [String: Any] = ["engine": command]
    if command == "apple" {
        guard args.count >= 4 else { exit(1) }
        req["wav"] = args[2]; req["language"] = args[3]
        if args.count > 4 { req["vocabulary"] = DictationPrefs.parseVocabulary(args[4]) }
    } else {
        guard args.count >= 5 else { exit(1) }
        req["model"] = args[2]; req["wav"] = args[3]; req["language"] = args[4]
        if args.count > 5 { req["prompt"] = args[5] }
    }
    let r = await handle(req)
    emit(r)
    // Libère le contexte Metal avant la sortie (sinon ggml s'arrête sur une assertion).
    whisperEngine.unload()
    exit(r["ok"] as? Bool == true ? 0 : 1)
case "serve":
    // Une requête à la fois, dans l'ordre : le modèle Whisper reste chargé entre deux segments.
    while let line = readLine() {
        guard let d = line.data(using: .utf8), let req = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            emit(["ok": false, "error": "bad request"]); continue
        }
        emit(await handle(req))
    }
    whisperEngine.unload()
default:
    FileHandle.standardError.write(Data("usage: fondation-speech status|install|apple|whisper|serve\n".utf8))
    exit(1)
}
