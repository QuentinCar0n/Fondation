import AVFoundation
import Foundation
import Testing
@testable import FondationKit

/// The player of one sound or video (#29), against slow and lost connections.
@MainActor @Suite(.serialized)
struct MediaEngineTests {
    private let bench = MediaBench()

    /// Long: the sound plays on while the main thread is held, and must not end before the test looks.
    private func engine(_ hash: String, seconds: Int = 1_200, at start: Double = 0) -> MediaEngine {
        let ref = bench.file(hash, MediaSamples.wave(seconds: seconds), name: "\(hash).wav", mime: "audio/wav")
        let made = MediaEngine(MediaFile(kind: .audio, place: .daemon(ref), filename: "\(hash).wav", seconds: Double(seconds)), at: start, cache: bench.cache)
        made.player.volume = 0
        return made
    }

    private func wait(_ what: Comment, _ done: () -> Bool) async throws {
        var patience = MediaPatience()
        while !done(), try await patience.more() {}
        #expect(done(), what)
    }

    /// Calls counted by a closure.
    private final class Count { var n = 0 }

    /// What the system says when no byte came for about ten seconds.
    private func giveUp(_ engine: MediaEngine, _ code: URLError.Code = .timedOut) {
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: engine.player.currentItem,
                                        userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: URLError(code)])
    }

    @Test func aSlowMomentOpensTheFileAgainAtTheSamePlace() async throws {
        let e = engine("a1", at: 12)
        e.prepare(); e.play()
        try await wait("plays") { e.state == .playing && e.position > 12.2 }
        let clock = MediaClock(), first = e.player.currentItem, at = e.position
        giveUp(e)
        #expect(e.player.currentItem !== first && e.state == .loading && e.wanted)
        try await wait("goes on") { e.state == .playing && e.position > at + 0.2 }
        #expect(e.position < at + clock.most)
        e.close()
    }

    /// The file is opened again and again without a byte: the player says 0 seconds, the person was at 12.
    @Test func aLongSilenceKeepsThePlace() async throws {
        let e = engine("g1", at: 12)
        MediaServerStub.with(bench.host) { $0.delay = 60 }
        e.prepare(); e.play()
        for _ in 0..<4 {
            giveUp(e)
            try await Task.sleep(for: .milliseconds(200))
            #expect(e.position == 12 && e.state == .loading)
        }
        let clock = MediaClock()
        MediaServerStub.with(bench.host) { $0.delay = 0 }
        try await wait("plays") { e.state == .playing && e.position > 12.2 }
        #expect(e.position < 12 + clock.most)
        e.close()
    }

    @Test func aHostThatNeverAnswersEndsAsOffline() async throws {
        let e = engine("b1")
        MediaServerStub.with(bench.host) { $0.delay = 60 }
        e.prepare(); e.play()
        #expect(e.state == .loading)
        for _ in 0..<12 {
            giveUp(e)
            #expect(e.state == .loading)
        }
        giveUp(e)
        #expect(e.state == .failed(.offline) && !e.wanted)
        // Asked again, it starts again.
        let given = e.player.currentItem
        MediaServerStub.with(bench.host) { $0.delay = 0 }
        e.prepare(); e.play()
        #expect(e.player.currentItem !== given)
        try await wait("plays") { e.state == .playing }
        e.close()
    }

    @Test func aPausedFileNeverShowsAFailure() async throws {
        let e = engine("c1")
        e.prepare(); e.play()
        try await wait("plays") { e.state == .playing }
        e.pause()
        giveUp(e)
        #expect(e.state == .paused)
        let given = e.player.currentItem, at = e.position
        e.prepare(); e.play()
        #expect(e.player.currentItem !== given && e.state == .loading)
        try await wait("goes on") { e.state == .playing && e.position > at }
        e.close()
    }

    /// The connection is lost during a pause: what the player has read ahead ends early.
    @Test(arguments: [true, false]) func aReadLostDuringAPauseIsNotTheEnd(byTheCard: Bool) async throws {
        let e = engine(byTheCard ? "h1" : "h2", seconds: 1_200)
        MediaServerStub.with(bench.host) { $0.delay = 0.25 }
        e.prepare(); e.play()
        try await wait("plays") { e.state == .playing && e.position > 0.2 }
        e.pause()
        MediaServerStub.with(bench.host) { $0.cuts = .max }
        try await wait("a read fails") { MediaStream.failure(of: e.player.currentItem?.asset) != nil }
        #expect(e.state == .paused)
        let at = e.position, clock = MediaClock()
        MediaServerStub.with(bench.host) { ($0.cuts, $0.delay) = (0, 0) }
        if byTheCard { e.prepare(); e.play() } else { e.player.play() }
        try await wait("goes on") { e.state == .playing && e.position > at + 0.2 }
        #expect(e.position < at + clock.most)
        e.seek(to: 1_100)
        try await wait("reads the rest") { e.state == .playing && e.position > 1_100.2 }
        e.close()
    }

    /// The connection is lost while the file plays, and is back before the player needs the bytes.
    /// What the system says at the end of what came: that it failed, or that it reached the end.
    @Test(arguments: [true, false]) func aReadLostWhileItPlaysIsAskedAgain(asTheEnd: Bool) async throws {
        let e = engine(asTheEnd ? "j1" : "j2", seconds: 1_200)
        MediaServerStub.with(bench.host) { $0.delay = 0.25 }
        e.prepare(); e.play()
        try await wait("plays") { e.state == .playing && e.position > 0.2 }
        MediaServerStub.with(bench.host) { $0.cuts = .max }
        try await wait("a read fails") { MediaStream.failure(of: e.player.currentItem?.asset) != nil }
        let first = e.player.currentItem, at = e.position, clock = MediaClock()
        MediaServerStub.with(bench.host) { ($0.cuts, $0.delay) = (0, 0) }
        NotificationCenter.default.post(name: asTheEnd ? AVPlayerItem.didPlayToEndTimeNotification : AVPlayerItem.failedToPlayToEndTimeNotification,
                                        object: first)
        #expect(e.player.currentItem !== first && e.state == .loading && e.wanted)
        try await wait("goes on") { e.state == .playing && e.position > at + 0.2 }
        #expect(e.position < at + clock.most)
        e.close()
    }

    @Test func givenUpDuringAPauseItSaysSoOnceAndCanOpenAgain() async throws {
        let e = engine("h3", at: 12)
        e.prepare(); e.play()
        try await wait("plays") { e.state == .playing && e.position > 12.2 }
        e.pause()
        let told = Count()
        e.onChange = { if e.gaveUp { told.n += 1 } }
        giveUp(e)
        giveUp(e)
        #expect(e.gaveUp && e.state == .paused && told.n == 1)
        let at = e.position
        e.renew()
        #expect(!e.gaveUp && e.state == .paused && e.position == at)
        e.player.play()
        try await wait("goes on") { e.state == .playing && e.position > at + 0.2 }
        e.close()
    }

    /// They play the player itself, and know nothing of a dictation or of the text being read aloud.
    @Test func aStartByTheControlsOfTheSystemIsTold() async throws {
        let e = engine("h4")
        let told = Count()
        e.onOutsideStart = { told.n += 1 }
        e.prepare(); e.play()
        try await wait("plays") { e.state == .playing }
        e.pause()
        try await Task.sleep(for: .milliseconds(200))
        #expect(e.state == .paused && told.n == 0)
        e.player.play()
        try await wait("plays again") { e.state == .playing }
        #expect(told.n == 1 && e.wanted)
        e.close()
    }

    @Test func startedAndPausedByTheControlsOfTheSystemItNeverWaitsForever() async throws {
        let e = engine("h5")
        MediaServerStub.with(bench.host) { $0.delay = 60 }
        e.prepare()
        e.pause()
        e.player.play()
        try await wait("waits for its bytes") { e.state == .loading }
        e.player.pause()
        try await wait("is paused") { e.state == .paused }
        e.close()
    }

    @Test func aFileThatFailedNeverStartsByItself() async throws {
        let e = engine("h6")
        MediaServerStub.with(bench.host) { $0.delay = 60 }
        e.prepare(); e.play()
        for _ in 0..<13 { giveUp(e) }
        #expect(e.state == .failed(.offline))
        MediaServerStub.with(bench.host) { $0.delay = 0 }
        try await Task.sleep(for: .milliseconds(800))
        #expect(e.state == .failed(.offline) && e.player.rate == 0)
        e.close()
    }

    // MARK: The audio session

    @Test func aFileThatCannotPlayLeavesTheMusicOfOthersAlone() async {
        let e = MediaEngine(MediaFile(kind: .audio, place: .host("/tmp/x.wav"), filename: "x.wav"), cache: bench.cache)
        e.prepare()
        #expect(e.state == .failed(.elsewhere))
        let taken = Count()
        await MediaPlayback.start(e, end: {}) { _ in
            taken.n += 1
            return true
        }
        #expect(taken.n == 0)
        e.close()
    }

    @Test func givenUpWhileTheSessionIsTakenItGivesItBack() async throws {
        let e = engine("i1"), given = Count()
        e.prepare()
        await MediaPlayback.start(e, end: { given.n += 1 }) { _ in
            e.pause()
            return true
        }
        #expect(given.n == 1 && e.state == .paused && e.player.rate == 0)
        // A dictation holds the microphone.
        e.prepare()
        await MediaPlayback.start(e, end: { given.n += 1 }) { _ in false }
        #expect(given.n == 1 && e.state == .paused && !e.wanted)
        e.prepare()
        await MediaPlayback.start(e, end: { given.n += 1 }) { _ in true }
        try await wait("plays") { e.state == .playing }
        #expect(given.n == 1)
        e.close()
    }

    @Test func pausedWhileItLoadsItStaysPaused() async throws {
        let e = engine("d1")
        MediaServerStub.with(bench.host) { $0.delay = 0.4 }
        e.prepare(); e.play()
        #expect(e.state == .loading)
        e.pause()
        #expect(e.state == .paused)
        try await Task.sleep(for: .milliseconds(900))
        #expect(e.state == .paused && e.player.rate == 0)
        e.close()
    }

    @Test func aFileThePlayerCannotReadSaysSo() async throws {
        let ref = bench.file("e1", Data(repeating: 7, count: 4_000), name: "x.wav", mime: "audio/wav")
        let e = MediaEngine(MediaFile(kind: .audio, place: .daemon(ref), filename: "x.wav", seconds: 3), cache: bench.cache)
        e.prepare(); e.play()
        try await wait("fails") { if case .failed = e.state { true } else { false } }
        #expect(e.state == .failed(.refused("This sound cannot be played.")))
        e.close()
    }

    /// A sound cited by its web address does not go through the daemon.
    @Test func aWebFileWithoutAConnectionIsNotCalledBroken() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        try MediaSamples.wave(seconds: 5).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let e = MediaEngine(MediaFile(kind: .audio, place: .url(url), filename: "x.wav"), cache: bench.cache)
        e.player.volume = 0
        e.prepare(); e.play()
        giveUp(e, .notConnectedToInternet)
        #expect(e.state == .failed(.offline))
        e.prepare(); e.play()
        giveUp(e, .cannotDecodeContentData)
        #expect(e.state == .failed(.refused("This sound cannot be played.")))
        e.close()
    }

    @Test func aVideoKnowsWhetherItHasASound() async throws {
        let ref = bench.file("f1", try await MediaSamples.video(seconds: 1), name: "v.mp4", mime: "video/mp4")
        let e = MediaEngine(MediaFile(kind: .video, place: .daemon(ref), filename: "v.mp4"), cache: bench.cache)
        e.prepare()
        #expect(await e.isSilent())
        try await wait("its length") { abs(e.duration - 1) < 0.2 }
        e.close()
    }
}
