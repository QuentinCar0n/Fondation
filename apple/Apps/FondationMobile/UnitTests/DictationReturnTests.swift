import FondationKit
import XCTest
@testable import FondationMobile

/// Back in the app during or after a dictation (#19): its chat is still on screen, its words are in that chat, and
/// a take that ended by itself still says why.
@MainActor
final class DictationReturnTests: XCTestCase {
    func testTheChatOfADictationIsNeverClosed() {
        func keeps(_ path: [MobileRoute], owner: String? = nil, phase: DictationSession.Phase = .idle, left: String? = nil,
                   waiting: Set<String> = []) -> Bool {
            MobileLaunchRoute.keepsDictation(path, owner: owner, phase: phase, left: left, waiting: waiting)
        }
        for phase in [DictationSession.Phase.preparing, .recording, .finishing] {
            XCTAssertTrue(keeps([.thread("a")], owner: "a", phase: phase))
        }
        XCTAssertTrue(keeps([.thread("a")], owner: "a", left: "a"), "the take ended while the person was away")
        XCTAssertTrue(keeps([.thread("a")], waiting: ["a"]), "its words wait for the chat, or sit there unsent")
        XCTAssertTrue(keeps([.thread("a"), .screen(.review(threadId: "a"))], owner: "a", phase: .recording), "a page opened from the chat")
        XCTAssertTrue(keeps([.draft("p")], owner: "draft:p", phase: .recording))

        XCTAssertFalse(keeps([.thread("a")], owner: "a"), "an old take, its words are sent")
        XCTAssertFalse(keeps([.thread("b")], owner: "a", phase: .recording), "another chat is on screen")
        XCTAssertFalse(keeps([.chatsList], owner: "draft:", phase: .recording), "the new chat is under the list")
        XCTAssertFalse(keeps([], waiting: ["a"]))
    }

    /// The whole way with the setting « New chat », as the iPhone and the iPad call it.
    func testElevenMinutesAwayCloseOnlyAChatWithoutDictation() {
        let d = UserDefaults.standard, setting = d.string(forKey: MobileOpenOnLaunch.key)
        d.set(MobileOpenOnLaunch.newChat.rawValue, forKey: MobileOpenOnLaunch.key)
        MSGlobalVoice.shared.pending["thr_dictated"] = [.init(text: "words")]
        defer {
            d.set(setting, forKey: MobileOpenOnLaunch.key)
            MSGlobalVoice.shared.pending["thr_dictated"] = nil
        }
        func back(to thread: String, after minutes: Double) -> [MobileRoute]? {
            let path = [MobileRoute.thread(thread)]
            MobileLaunchRoute.didEnterBackground(path: path, at: Date().addingTimeInterval(-minutes * 60))
            return MobileLaunchRoute.resumeState(current: path, isLive: { _ in false })
        }
        XCTAssertNil(back(to: "thr_dictated", after: 11))
        XCTAssertEqual(back(to: "thr_other", after: 11), [])
        XCTAssertNil(back(to: "thr_other", after: 9))
    }

    /// The Live Activity of a take made in a new chat opens the composer that has it: only what is above it closes.
    func testTheActivityOfANewChatOpensItsComposer() {
        func back(_ path: [MobileRoute], owner: String? = "draft:p", homeShows: Bool = false) -> [MobileRoute] {
            MobileLaunchRoute.back(to: owner, in: path, homeShows: homeShows)
        }
        XCTAssertEqual(back([.chatsList, .draft("p"), .screen(.review(threadId: "a"))]), [.chatsList, .draft("p")])
        XCTAssertEqual(back([.chatsList, .draft("p")], homeShows: true), [.chatsList, .draft("p")], "it is on screen")
        XCTAssertEqual(back([.chatsList, .thread("a")], homeShows: true), [])
        XCTAssertEqual(back([.thread("a")]), [.draft("p")], "the home shows another project")
        XCTAssertEqual(back([.thread("a")], owner: "draft:"), [.draft(nil)])
        XCTAssertEqual(back([.thread("a")], owner: nil), [])
    }

    /// The home can be built again under a chat while the person speaks: it stays the new chat being dictated.
    func testTheHomeStaysTheNewChatBeingDictated() {
        for phase in [DictationSession.Phase.preparing, .recording, .finishing] {
            XCTAssertTrue(MobileLaunchRoute.isDictated("draft:p", phase: phase, waiting: []))
        }
        XCTAssertTrue(MobileLaunchRoute.isDictated("draft:p", phase: .idle, waiting: ["draft:p"]), "its last words wait for it")
        XCTAssertFalse(MobileLaunchRoute.isDictated("draft:p", phase: .idle, waiting: ["draft:q"]))
        XCTAssertFalse(MobileLaunchRoute.isDictated("thr_a", phase: .recording, waiting: []), "a chat is not a new chat")
    }

    /// The microphone of another chat, tapped while the last take becomes text: the words go to the first chat.
    func testATakeKeepsItsChatUntilItsTextIsThere() {
        let voice = MSGlobalVoice()
        defer { MSDictationLive.shared.dismissIssues() } // `deliver` offers them
        XCTAssertTrue(voice.claim("thr_a", label: "A", phase: .idle))
        for phase in [DictationSession.Phase.preparing, .recording, .finishing] {
            XCTAssertFalse(voice.claim("thr_b", label: "B", phase: phase))
        }
        voice.deliver("words")
        XCTAssertEqual(voice.pending["thr_a"]?.map(\.text), ["words"])
        XCTAssertNil(voice.pending["thr_b"])

        XCTAssertTrue(voice.claim("thr_b", label: "B", phase: .idle))
        XCTAssertEqual(voice.ownerKey, "thr_b")
        XCTAssertEqual(voice.label, "B")
    }

    /// iOS may end the app before the person is back: the reason is there at the next launch, until a new take.
    func testTheReasonOfAnEndIsReadAgainAfterALaunch() {
        let d = UserDefaults.standard, key = MSDictationLive.endReasonKey
        d.set("Microphone unavailable", forKey: key)
        defer { d.removeObject(forKey: key) }
        let live = MSDictationLive()
        XCTAssertEqual(live.endReason, "Microphone unavailable")
        live.willStart()
        XCTAssertNil(live.endReason)
        XCTAssertNil(d.string(forKey: key))
    }

    /// What the Lock Screen and the Dynamic Island show once iOS has killed the app: no clock, no buttons.
    func testAStaleActivityShowsTheEndOfTheRecording() {
        let start = Date()
        let state = FondationDictationAttributes.ContentState(status: "recording", startedAt: start, level: 0.6, segments: 2, takeId: "t")
        XCTAssertEqual(state.shown(stale: false), state)
        XCTAssertEqual(state.shown(stale: true), FondationDictationAttributes.ContentState(
            status: "stopped", startedAt: start, message: "Transcribes when you open Fondation", takeId: "t"))
        let done = FondationDictationAttributes.ContentState(status: "done", startedAt: start)
        XCTAssertEqual(done.shown(stale: true), done)
    }

    /// Resume from the Lock Screen or Siri reports the answer of the microphone, not the tap.
    func testResumeSaysWhenTheMicrophoneIsRefused() async throws {
        let app = FondationDictationBridge.resume
        defer { FondationDictationBridge.resume = app }
        FondationDictationBridge.resume = { false }
        do {
            _ = try await DictationResumeIntent().perform()
            XCTFail("a refused microphone reported a success")
        } catch { XCTAssertEqual(error as? DictationIntentError, .microphoneRefused) }
        FondationDictationBridge.resume = { true }
        _ = try await DictationResumeIntent().perform()
    }
}
