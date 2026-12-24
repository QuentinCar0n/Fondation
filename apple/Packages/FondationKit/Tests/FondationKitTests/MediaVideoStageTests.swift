import AVFoundation
import Foundation
import Testing
@testable import FondationKit

/// The video that plays in its card (#29).
@MainActor @Suite(.serialized)
struct MediaVideoStageTests {
    /// Not the ones of the app: other tests dictate and play at the same time.
    private let arbiter = AudioSessionArbiter()
    private let stage: MediaVideoStage

    init() { stage = MediaVideoStage(arbiter: arbiter) }

    private func clip(_ body: (MediaFile) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try await MediaSamples.video(seconds: 3).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try await body(MediaFile(kind: .video, place: .url(url), filename: "clip.mp4", seconds: 3))
        stage.stop()
    }

    /// Paused, a video that lost its connection plays no more from the controls of the system.
    @Test func givenUpDuringAPauseItsStillPictureComesBackAndItsPlaceIsKept() async throws {
        try await clip { file in
            stage.play(file, card: "a", at: 1)
            stage.pause()
            let item = try #require(stage.session("a")?.engine.player.currentItem)
            NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item,
                                            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: URLError(.timedOut)])
            #expect(stage.session == nil)
            #expect((1..<2).contains(stage.position(of: file)))
            stage.play(file, card: "a")
            #expect(stage.session("a")?.engine.position ?? 0 >= 1)
        }
    }

    #if os(macOS)
    /// "Full screen" plays the film, then waits for the card to show it. A film that stops meanwhile fills nothing.
    @Test func fullScreenWaitsForItsCardAndEndsWithTheFilm() async throws {
        try await clip { file in
            let asked = Task { await stage.playFullScreen(file, card: "c") }
            for _ in 0..<40 where stage.session("c") == nil { try await Task.sleep(for: .milliseconds(25)) }
            let session = try #require(stage.session("c"))
            #expect(session.active)
            #expect(!session.fullScreen && session.screen.window == nil, "no card shows it")
            session.fillScreen()
            #expect(!session.fullScreen)
            stage.stop()
            let end = ContinuousClock.now + .seconds(2)
            await asked.value
            #expect(ContinuousClock.now < end)
        }
    }
    #endif

    @Test func theControlsOfTheSystemDoNotPlayDuringADictation() async throws {
        try await clip { file in
            let lease = arbiter.acquireDictation()
            defer { arbiter.release(lease) }
            stage.play(file, card: "b")
            #expect(stage.session == nil)
            arbiter.release(lease)
            stage.play(file, card: "b")
            let session = try #require(stage.session)
            let next = arbiter.acquireDictation()
            defer { arbiter.release(next) }
            session.engine.pause()
            session.engine.player.play()
            for _ in 0..<40 where session.engine.player.rate > 0 { try await Task.sleep(for: .milliseconds(25)) }
            #expect(session.engine.player.rate == 0 && !session.active)
        }
    }
}
