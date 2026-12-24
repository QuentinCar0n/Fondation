#if DEBUG
import Foundation
import os
@preconcurrency import AVFoundation

/// Test bench only (scripts/e2e-user/CONTRACT.md): a take that hears a made sound, never the microphone of the Mac.
/// `FONDATION_DICTATION_SOUND`, a launch argument or the environment, lists seconds of quiet room and of voice in turn:
/// "3 0.3 2 1" is 3 s of room, a syllable of 0.3 s, 2 s of room, 1 s of voice, then the room until the take ends. The
/// word "call" between two numbers pauses the take there, as a phone call does, until Resume.
/// Each voice has its own pitch, so the bench's engine (fixtures/speech-helper.mjs) answers one word per voice and a
/// lost or repeated second shows in the text. The word "live" anywhere adds the live words of a phone (`DictationBenchWords`).
final class DictationBenchSound: DictationAudioSource, @unchecked Sendable {
    static var asked: String? {
        let raw = UserDefaults.standard.string(forKey: "FONDATION_DICTATION_SOUND")
            ?? ProcessInfo.processInfo.environment["FONDATION_DICTATION_SOUND"]
        return raw?.isEmpty == false ? raw : nil
    }

    static func hardware(_ pattern: String) -> DictationHardware {
        let live = pattern.split(separator: " ").contains("live")
        var hardware = DictationHardware(makeSource: { DictationBenchSound(pattern) }, microphoneAllowed: { true }, speechAuthorized: { live })
        if live { hardware.liveEngine = { DictationBenchWords(DictationBenchSound(pattern), $0) } }
        return hardware
    }

    /// Voices heard since the launch: the words of a second take follow those of the first.
    private static let voices = OSAllocatedUnfairLock(initialState: 0)
    private static let room: Float = 0.0004
    private static let step = 0.05

    private let parts: [(voice: Bool, seconds: Double)]
    /// Samples where a call comes.
    private var calls: [Int] = []
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "fondation.dictation.bench")
    private var timer: DispatchSourceTimer?
    private var paused = false
    private var clock = 0
    private var first = 0
    var onInterrupted: (@Sendable (String) -> Void)?
    var onPause: (@Sendable (Bool, String) -> Void)?
    var name: String { "bench" }

    init(_ pattern: String) {
        var parts: [(voice: Bool, seconds: Double)] = []
        for word in pattern.split(separator: " ") {
            if let seconds = Double(word) {
                parts.append((parts.count % 2 == 1, seconds))
            } else if word != "live" {
                calls.append(Int(parts.map(\.seconds).reduce(0, +) * Double(dictationSampleRate)))
            }
        }
        self.parts = parts
    }

    func start(buffers: @escaping Buffers, samples: @escaping Samples) throws -> AVAudioFormat {
        let count = parts.filter(\.voice).count
        first = Self.voices.withLock { n in defer { n += count }; return n }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(dictationSampleRate), channels: 1, interleaved: false)!
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.step, repeating: Self.step, leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            guard let self, !self.lock.withLock({ self.paused }) else { return }
            let n = Int(Self.step * Double(dictationSampleRate))
            let sound = (self.clock..<self.clock + n).map(self.sample)
            self.clock += n
            if let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) {
                b.frameLength = AVAudioFrameCount(n)
                sound.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: n) }
                buffers(b)
            }
            samples(sound, AudioChunker.rms(sound[...]))
            if let call = self.calls.first, self.clock >= call {
                self.calls.removeFirst()
                self.lock.withLock { self.paused = true }
                self.onPause?(true, "Paused by a call or another app")
            }
        }
        lock.withLock { self.timer = timer }
        timer.resume()
        return format
    }

    /// The sample `i` of the take: 16 kHz, paused time not counted.
    func sample(_ i: Int) -> Float {
        let hiss = Self.room * (i % 2 == 0 ? 1 : -1)
        let t = Double(i) / Double(dictationSampleRate)
        var begin = 0.0, voice = first
        for p in parts {
            if t < begin + p.seconds {
                guard p.voice else { return hiss }
                // Fades of 20 ms: a voice does not click.
                let edge = min(1, min(t - begin, begin + p.seconds - t) / 0.02)
                return Float(0.35 * edge * sin(2 * .pi * Self.pitch(voice) * (t - begin)))
            }
            begin += p.seconds
            if p.voice { voice += 1 }
        }
        return hiss
    }

    /// The words of the take that runs, as live recognition hears them. It misses one in five, which only the engine finds.
    func liveWords() -> [TimedWord] {
        var voice = Self.voices.withLock { $0 } - parts.filter(\.voice).count, begin = 0.0
        var words: [TimedWord] = []
        for p in parts {
            if p.voice {
                if voice % 5 != 4 { words.append(TimedWord(text: Self.words[voice % 10], start: begin, end: begin + p.seconds)) }
                voice += 1
            }
            begin += p.seconds
        }
        return words
    }

    /// Same list as `WORDS` of fixtures/speech-helper.mjs.
    private static let words = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india", "juliet"]

    static func pitch(_ voice: Int) -> Double { 300 + 100 * Double(voice % 10) }

    func pause() {
        lock.withLock { paused = true }
        onPause?(true, "Paused")
    }

    func resume() async -> Bool {
        lock.withLock { paused = false }
        onPause?(false, "Resumed")
        return true
    }

    func stop() {
        lock.withLock { defer { timer = nil }; return timer }?.cancel()
        queue.sync {}
    }
}

/// The live words of a made sound: each one comes when its voice ends, and the text of the engine takes their place later.
final class DictationBenchWords: LiveImpl, @unchecked Sendable {
    private let all: [TimedWord]
    private let onUpdate: AppleLiveTranscriber.Update
    private let lock = NSLock()
    private var clock = 0
    private var said = 0

    init(_ sound: DictationBenchSound, _ onUpdate: @escaping AppleLiveTranscriber.Update) {
        all = sound.liveWords(); self.onUpdate = onUpdate
    }

    private var heard: [TimedWord] { all.filter { $0.end * Double(dictationSampleRate) <= Double(clock) } }

    func append(_ buffer: AVAudioPCMBuffer) {
        let new = lock.withLock { () -> [TimedWord]? in
            clock += Int(buffer.frameLength)
            let words = heard
            guard words.count > said else { return nil }
            said = words.count
            return words
        }
        if let new { onUpdate(new, .en) }
    }

    func finish() async -> (words: [TimedWord], language: DictationLanguage) { (lock.withLock { heard }, .en) }
    var stoppedAt: Double? { nil }
    func cancel() {}
}
#endif
