import AVFoundation
import Foundation
import Testing
@testable import FondationKit

/// The one sound player of the app (#29).
@MainActor @Suite(.serialized)
struct MediaAudioPlayerTests {
    private let bench = MediaBench()
    /// Not the one of the app: other tests dictate at the same time.
    private let arbiter = AudioSessionArbiter()
    private let player: MediaAudioPlayer

    init() { player = MediaAudioPlayer(cache: bench.cache, quiet: true, arbiter: arbiter) }

    /// Long: the sound plays on while the main thread is held, and must not end before the test looks.
    private func sound(_ hash: String, seconds: Int = 1_200, said: Double? = nil) -> MediaFile {
        let ref = bench.file(hash, MediaSamples.wave(seconds: seconds), name: "\(hash).wav", mime: "audio/wav")
        return MediaFile(kind: .audio, place: .daemon(ref), filename: "\(hash).wav", seconds: said ?? Double(seconds))
    }

    private func wait(_ what: Comment, _ done: () -> Bool) async throws {
        var patience = MediaPatience()
        while !done(), try await patience.more() {}
        #expect(done(), what)
    }

    /// Where the sound is once it no longer moves.
    private func still(_ f: MediaFile) async throws -> Double {
        var at = player.position(of: f)
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(300))
            if player.position(of: f) == at { return at }
            at = player.position(of: f)
        }
        Issue.record("the sound still plays")
        return at
    }

    @Test func itPlaysPausesAndGoesOnWhereItStopped() async throws {
        let f = sound("a1")
        #expect(player.phase(of: f) == .paused && player.duration(of: f) == 1_200)
        player.toggle(f)
        #expect(player.phase(of: f) == .loading)
        try await wait("plays") { player.phase(of: f) == .playing && player.position > 0.3 }
        player.toggle(f)
        #expect(player.phase(of: f) == .paused)
        let at = try await still(f)
        #expect(at > 0.3)
        player.toggle(f)
        try await wait("goes on") { player.phase(of: f) == .playing && player.position > at + 0.2 }
        player.stop()
    }

    /// A recording of one minute said 1:00, then 0:59 once it played: the decoder finds some hundredths less.
    @Test(arguments: [(said: 1_199.97, shown: 1_199.97), (said: 1_215, shown: 1_200)])
    func theLengthOnTheCardStaysWhenTheSoundOpens(_ c: (said: Double, shown: Double)) async throws {
        let f = sound("a\(Int(c.said))", said: c.said)
        #expect(player.duration(of: f) == c.said)
        player.play(f)
        try await wait("plays") { player.phase(of: f) == .playing && player.duration == 1_200 }
        #expect(player.duration(of: f) == c.shown)
        player.stop()
        #expect(player.duration(of: f) == c.shown)
    }

    @Test func oneSoundAtATimeAndEachKeepsItsPlace() async throws {
        let a = sound("b1"), b = sound("b2")
        player.seek(a, to: 12)
        #expect(player.position(of: a) == 12 && player.file == nil) // moved before it ever played
        let clock = MediaClock()
        player.play(a)
        try await wait("a from 12") { player.phase(of: a) == .playing && player.position > 12.2 }
        #expect(player.position < 12 + clock.most)
        let next = MediaClock()
        player.play(b)
        #expect(player.phase(of: a) == .paused && player.position(of: a) > 12)
        try await wait("b from the start") { player.phase(of: b) == .playing && player.position > 0.1 }
        #expect(player.position < next.most)
        player.play(a)
        try await wait("a goes on") { player.phase(of: a) == .playing }
        #expect(player.position >= 12)
        player.stop()
        #expect(player.file == nil && player.position(of: a) >= 12)
    }

    @Test func aSeekStaysInsideTheSound() async throws {
        let f = sound("c1")
        player.seek(f, to: -4)
        #expect(player.position(of: f) == 0)
        player.seek(f, to: 9_000)
        #expect(player.position(of: f) == 1_200)
        player.seek(f, to: 5)
        player.play(f)
        try await wait("plays") { player.phase(of: f) == .playing }
        let clock = MediaClock()
        player.seek(f, to: 20)
        #expect(player.position(of: f) == 20)
        try await wait("from there") { player.position > 20.2 }
        #expect(player.position < 20 + clock.most)
        player.stop()
    }

    @Test func atTheEndItIsReadyToStartAgain() async throws {
        let f = sound("d1", seconds: 2)
        player.seek(f, to: 1.5)
        player.play(f)
        try await wait("ends") { player.file == nil }
        #expect(player.position(of: f) == 0 && player.phase(of: f) == .paused)
    }

    /// A sound cited in a message: nobody said how long it is.
    @Test func aLengthLearnedOnceIsKept() async throws {
        let known = sound("d2"), f = MediaFile(kind: .audio, place: known.place, filename: "d2.wav")
        #expect(player.duration(of: f) == 0)
        player.play(f)
        try await wait("the length") { player.duration(of: f) > 1_199 }
        player.stop()
        #expect(player.file == nil && player.duration(of: f) > 1_199)
    }

    @Test func aSoundThatIsGoneSaysSo() async throws {
        let ref = MediaFileRef(baseURL: URL(string: "http://\(bench.host)")!, hash: "dead", filename: "x.wav", mime: "audio/wav", size: 100)
        let f = MediaFile(kind: .audio, place: .daemon(ref), filename: "x.wav", seconds: 3)
        player.play(f)
        try await wait("fails") { player.phase(of: f) == .failed(.gone("This file is no longer kept.")) }
        player.stop()
    }

    @Test func aDictationPausesItAndHoldsTheNextOne() async throws {
        let f = sound("e1")
        player.play(f)
        try await wait("plays") { player.phase(of: f) == .playing }
        let lease = arbiter.acquireDictation()
        try await wait("pauses") { player.phase(of: f) == .paused }
        var said: String?
        MediaPlayback.onRefused = { said = $0 }
        player.play(f)
        #expect(player.phase(of: f) == .paused && said == "Playback waits until the dictation ends.")
        MediaPlayback.onRefused = nil
        arbiter.release(lease)
        player.play(f)
        try await wait("plays again") { player.phase(of: f) == .playing }
        player.stop()
    }
}
