import Foundation
import Testing
@preconcurrency import AVFoundation
@testable import FondationSpeech

/// Sonde matérielle (vrai micro) : désactivée par défaut, `FONDATION_MIC_PROBE=1 swift test --filter MicHardwareProbe`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["FONDATION_MIC_PROBE"] == "1"))
struct MicHardwareProbe {
    final class Stats: @unchecked Sendable {
        let lock = NSLock()
        var buffers = 0, samples = 0
        var maxLevel: Float = 0
        func add(_ n: Int, _ l: Float) { lock.withLock { samples += 1; maxLevel = max(maxLevel, l) } }
        func buf() { lock.withLock { buffers += 1 } }
    }

    @Test func threeConsecutiveTakes() async throws {
        for take in 1...3 {
            let r = DictationRecorder()
            let s = Stats()
            let live = AppleLiveTranscriber(language: .en, vocabulary: [], lastDetected: nil) { w, _ in
                if !w.isEmpty { print("take \(take) words: \(w.map(\.text).joined(separator: " "))") }
            }
            let fmt = try r.start(buffers: { b in s.buf(); live.append(b) }, samples: { a, l in s.add(a.count, l) })
            try await live.start(inputFormat: fmt)
            try await Task.sleep(for: .seconds(3))
            r.stop()
            let res = await live.finish()
            print("take \(take): format=\(fmt) buffers=\(s.buffers) sampleCallbacks=\(s.samples) maxLevel=\(s.maxLevel) finalWords=\(res.words.count)")
        }
    }

    /// Même fichier de parole, injecté dans AppleLiveTranscriber au format du micro, 3 fois de suite.
    @Test(arguments: [DictationLanguage.en, .auto]) func appleLiveAcrossTakes(_ lang: DictationLanguage) async throws {
        let url = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FONDATION_SPEECH_FILE"] ?? "/tmp/speech.aiff")
        let file = try AVAudioFile(forReading: url)
        let mic = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
        let src = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: src)
        let conv = AVAudioConverter(from: file.processingFormat, to: mic)!
        let all = AVAudioPCMBuffer(pcmFormat: mic, frameCapacity: AVAudioFrameCount(Double(file.length) * 24_000 / file.processingFormat.sampleRate) + 1024)!
        var fed = false
        conv.convert(to: all, error: nil) { _, st in if fed { st.pointee = .endOfStream; return nil }; fed = true; st.pointee = .haveData; return src }
        var last: DictationLanguage? = nil
        for take in 1...3 {
            let live = AppleLiveTranscriber(language: lang, vocabulary: [], lastDetected: last) { _, _ in }
            try await live.start(inputFormat: mic)
            var off: AVAudioFrameCount = 0
            while off < all.frameLength {
                let n = min(2048, all.frameLength - off)
                let b = AVAudioPCMBuffer(pcmFormat: mic, frameCapacity: n)!
                b.frameLength = n
                memcpy(b.floatChannelData![0], all.floatChannelData![0] + Int(off), Int(n) * 4)
                live.append(b)
                off += n
                try await Task.sleep(for: .milliseconds(20))
            }
            let t0 = Date()
            let r = await live.finish()
            last = r.language
            print("live \(lang) take \(take): lang=\(r.language) words=\(r.words.count) finish=\(Int(Date().timeIntervalSince(t0)*1000))ms text=\(r.words.map(\.text).joined(separator: " "))")
        }
    }

    /// Session complète sur le vrai micro, 3 prises : diagnostic de chaque prise.
    @MainActor @Test func sessionOnRealMicrophone() async throws {
        let hw = DictationHardware(makeSource: { DictationRecorder() }, microphoneAllowed: { true }, speechAuthorized: { true })
        let session = DictationSession(hardware: hw)
        for _ in 1...3 {
            var done = false
            session.start(settings: DictationSettings(engine: .apple, language: .en), backends: DictationBackends(environment: nil, isMac: true)) { _, f in if f { done = true } }
            while session.phase != .recording && session.error == nil { try await Task.sleep(for: .milliseconds(20)) }
            try await Task.sleep(for: .seconds(3))
            session.stop()
            while !(done || (session.phase == .idle && session.error != nil)) { try await Task.sleep(for: .milliseconds(20)) }
            print(session.lastDiagnostics ?? "no diag, error=\(String(describing: session.error))")
        }
    }
}
