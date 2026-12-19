import Foundation

/// Fréquence de l'audio envoyé aux moteurs de transcription par segments (Whisper, cloud, Mac).
public let dictationSampleRate = 16_000

/// Un segment d'audio mono 16 kHz, avec sa position dans la dictée.
public struct AudioChunk: Equatable, Sendable {
    public var index: Int
    /// Début et fin dans la dictée, en secondes.
    public var start: Double
    public var end: Double
    public var samples: [Float]
    /// Faux si le segment ne contient que du silence : il n'est pas envoyé (Whisper y invente du texte).
    public var hasSpeech: Bool

    public var duration: Double { end - start }
}

/// Découpe la dictée en segments pour les moteurs qui transcrivent un fichier (Whisper, cloud, Mac) :
/// un segment se ferme sur un silence une fois `minSeconds` atteint, ou de force à `maxSeconds`
/// (au point le plus calme des dernières secondes). Les longues dictées restent ainsi sous les limites
/// des API (25 Mo, 30 s de fenêtre Whisper) et le texte arrive pendant que l'on parle.
public struct AudioChunker: Sendable {
    public var minSeconds: Double
    public var maxSeconds: Double
    /// Silence qui ferme un segment.
    public var silenceSeconds: Double
    /// Niveau RMS sous lequel une trame de 30 ms est du silence.
    public var silenceRMS: Float

    private static let frame = dictationSampleRate * 30 / 1000
    private var pending: [Float] = []
    private var pendingStart = 0       // en échantillons depuis le début de la dictée
    private var nextIndex = 0
    private var trailingSilentFrames = 0
    private var speechFrames = 0
    private var scanned = 0            // échantillons de `pending` déjà analysés en trames

    public init(minSeconds: Double = 6, maxSeconds: Double = 24, silenceSeconds: Double = 0.6, silenceRMS: Float = 0.012) {
        self.minSeconds = minSeconds; self.maxSeconds = maxSeconds; self.silenceSeconds = silenceSeconds; self.silenceRMS = silenceRMS
    }

    public static func rms(_ s: ArraySlice<Float>) -> Float {
        guard !s.isEmpty else { return 0 }
        var sum: Float = 0
        for v in s { sum += v * v }
        return (sum / Float(s.count)).squareRoot()
    }

    /// Ajoute de l'audio et rend les segments fermés.
    public mutating func append(_ samples: [Float]) -> [AudioChunk] {
        pending.append(contentsOf: samples)
        var out: [AudioChunk] = []
        let f = Self.frame
        while scanned + f <= pending.count {
            let level = Self.rms(pending[scanned..<scanned + f])
            scanned += f
            if level < silenceRMS { trailingSilentFrames += 1 } else { trailingSilentFrames = 0; speechFrames += 1 }
            let seconds = Double(scanned) / Double(dictationSampleRate)
            let silentFor = Double(trailingSilentFrames * f) / Double(dictationSampleRate)
            if seconds >= minSeconds && silentFor >= silenceSeconds {
                // Coupe au milieu du silence : le mot suivant n'est pas tronqué.
                let cut = scanned - trailingSilentFrames * f / 2
                out.append(close(at: cut))
            } else if seconds >= maxSeconds {
                out.append(close(at: quietestCut()))
            }
        }
        return out
    }

    /// Ferme le dernier segment (fin de la dictée).
    public mutating func flush() -> AudioChunk? {
        guard !pending.isEmpty else { return nil }
        // Les trames non analysées comptent comme parole si elles sont au-dessus du seuil.
        let f = Self.frame
        while scanned < pending.count {
            let end = min(scanned + f, pending.count)
            if Self.rms(pending[scanned..<end]) >= silenceRMS { speechFrames += 1 }
            scanned = end
        }
        return close(at: pending.count)
    }

    /// Point le plus calme des 3 dernières secondes analysées (coupe forcée).
    private func quietestCut() -> Int {
        let f = Self.frame
        let window = min(scanned / f, 3 * dictationSampleRate / f)
        var best = scanned, bestLevel = Float.greatestFiniteMagnitude
        for i in 0..<window {
            let end = scanned - i * f
            let level = Self.rms(pending[(end - f)..<end])
            if level < bestLevel { bestLevel = level; best = end - f / 2 }
        }
        return best
    }

    private mutating func close(at cut: Int) -> AudioChunk {
        let cut = max(0, min(cut, pending.count))
        let head = Array(pending[0..<cut])
        let rate = Double(dictationSampleRate)
        // Au moins 0,25 s de parole pour envoyer le segment.
        let minSpeechFrames = Int(0.25 * rate) / Self.frame
        let chunk = AudioChunk(index: nextIndex, start: Double(pendingStart) / rate, end: Double(pendingStart + cut) / rate,
                               samples: head, hasSpeech: speechFrames >= max(1, minSpeechFrames))
        nextIndex += 1
        pendingStart += cut
        pending.removeFirst(cut)
        scanned = max(0, scanned - cut)
        // Recompte la parole déjà analysée dans le reste.
        speechFrames = 0
        trailingSilentFrames = 0
        var i = 0
        while i + Self.frame <= scanned {
            if Self.rms(pending[i..<i + Self.frame]) >= silenceRMS { speechFrames += 1; trailingSilentFrames = 0 } else { trailingSilentFrames += 1 }
            i += Self.frame
        }
        return chunk
    }
}

/// WAV PCM 16 bits mono : le format le plus simple que lisent Whisper, Apple et toutes les API cloud.
public enum WAVCodec {
    public static func encode(_ samples: [Float], sampleRate: Int = dictationSampleRate) -> Data {
        var d = Data(capacity: 44 + samples.count * 2)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + samples.count * 2))
        d.append(contentsOf: Array("WAVE".utf8)); d.append(contentsOf: Array("fmt ".utf8))
        u32(16); u16(1); u16(1); u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(samples.count * 2))
        var bytes = [UInt8](repeating: 0, count: samples.count * 2)
        for (i, s) in samples.enumerated() {
            let c = s.isFinite ? max(-1, min(1, s)) : 0
            let v = UInt16(bitPattern: Int16((c * 32767).rounded()))
            bytes[2 * i] = UInt8(v & 0xFF)
            bytes[2 * i + 1] = UInt8(v >> 8)
        }
        d.append(contentsOf: bytes)
        return d
    }

    /// Lit un WAV PCM 16 bits (mono, ou premier canal) ; rend les échantillons et la fréquence.
    public static func decode(_ data: Data) -> (samples: [Float], sampleRate: Int)? {
        let b = [UInt8](data)
        guard b.count >= 12, String(bytes: b[0..<4], encoding: .ascii) == "RIFF", String(bytes: b[8..<12], encoding: .ascii) == "WAVE" else { return nil }
        func u32(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24 }
        func u16(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
        var o = 12, rate = 0, channels = 1, bits = 0
        while o + 8 <= b.count {
            let id = String(bytes: b[o..<o + 4], encoding: .ascii) ?? ""
            let size = u32(o + 4)
            if id == "fmt " && o + 24 <= b.count {
                guard u16(o + 8) == 1 else { return nil }
                channels = max(1, u16(o + 10)); rate = u32(o + 12); bits = u16(o + 22)
            } else if id == "data" {
                guard bits == 16, rate > 0 else { return nil }
                let end = min(b.count, o + 8 + size)
                var out: [Float] = []
                out.reserveCapacity((end - o - 8) / (2 * channels))
                var p = o + 8
                while p + 2 * channels <= end {
                    out.append(Float(Int16(bitPattern: UInt16(b[p]) | UInt16(b[p + 1]) << 8)) / 32768)
                    p += 2 * channels
                }
                return (out, rate)
            }
            o += 8 + size + (size & 1)
        }
        return nil
    }

    /// Rééchantillonnage linéaire (suffisant pour la parole) vers 16 kHz.
    public static func resample(_ s: [Float], from rate: Int, to target: Int = dictationSampleRate) -> [Float] {
        guard rate != target, rate > 0, !s.isEmpty else { return s }
        let n = Int(Double(s.count) * Double(target) / Double(rate))
        var out = [Float](repeating: 0, count: n)
        let step = Double(rate) / Double(target)
        for i in 0..<n {
            let x = Double(i) * step
            let j = Int(x), t = Float(x - Double(j))
            let a = s[min(j, s.count - 1)], c = s[min(j + 1, s.count - 1)]
            out[i] = a + (c - a) * t
        }
        return out
    }
}
