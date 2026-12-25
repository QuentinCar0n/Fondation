import Foundation
import Testing
@testable import FondationKit

/// The words of a sound (#29): asked once, followed until they are there.
@MainActor
struct MediaTranscriptTests {
    /// Answers in order, then the last one again.
    private final class Daemon: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [(Int, String)]
        private var said: [String] = []
        init(_ answers: [(Int, String)]) { self.answers = answers }

        var asked: [String] { lock.withLock { said } }

        func send(_ request: URLRequest) throws -> (Data, URLResponse) {
            let (status, body) = lock.withLock {
                said.append("\(request.httpMethod ?? "") \(request.url?.path ?? "")")
                return answers.count > 1 ? answers.removeFirst() : answers[0]
            }
            if status == 0 { throw URLError(.networkConnectionLost) }
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func transcript(_ answers: [(Int, String)]) -> (MediaTranscript, Daemon) {
        let daemon = Daemon(answers)
        let ref = MediaFileRef(baseURL: URL(string: "http://127.0.0.1:1")!, hash: "5e10", filename: "note.m4a", mime: "audio/mp4", size: 9)
        return (MediaTranscript(ref, pause: .milliseconds(1)) { try daemon.send($0) }, daemon)
    }

    private let ready = #"{"state":"ready","engine":"whisper","segments":[{"start_ms":0,"end_ms":55100,"text":"Good morning."},{"start_ms":55100,"end_ms":61500,"text":"See you."}]}"#

    @Test func itIsAskedThenFollowed() async throws {
        let (t, daemon) = transcript([(200, #"{"state":"none"}"#), (202, #"{"state":"working","progress":0}"#), (200, #"{"state":"working","progress":0.4}"#), (200, ready)])
        await t.load()
        guard case .ready(let segments) = t.state else { Issue.record("\(t.state)"); return }
        #expect(segments.map(\.start) == [0, 55.1])
        #expect(MediaTranscript.text(segments) == "Good morning.\n\nSee you.")
        let path = "/api/media/transcripts/5e10"
        #expect(daemon.asked == ["GET \(path)", "POST \(path)", "GET \(path)", "GET \(path)"])
    }

    @Test func aTranscriptAlreadyMadeShowsAtOnce() async {
        let (t, daemon) = transcript([(200, ready)])
        await t.load()
        #expect(daemon.asked.count == 1)
    }

    @Test func aFailureSaysWhyAndCanBeAskedAgain() async {
        let (t, daemon) = transcript([(200, #"{"state":"failed","error":"This file has no sound that can be read."}"#), (202, #"{"state":"working"}"#), (200, #"{"state":"ready","segments":[]}"#)])
        await t.load()
        #expect(t.state == .failed("This file has no sound that can be read."))
        await t.load(again: true)
        #expect(t.state == .ready([]))
        #expect(daemon.asked[1].hasPrefix("POST"))
    }

    @Test func aLostSecondDoesNotStopTheWork() async {
        let (t, _) = transcript([(202, #"{"state":"working","progress":0.2}"#), (0, ""), (503, ""), (200, ready)])
        await t.load()
        if case .ready(let segments) = t.state { #expect(segments.count == 2) } else { Issue.record("\(t.state)") }
    }

    @Test func aHostThatIsGoneAndARefusal() async {
        let (gone, daemon) = transcript([(0, "")])
        await gone.load()
        #expect(gone.state == .failed("The host did not answer.") && daemon.asked.count == 4)
        let (refused, _) = transcript([(415, #"{"error":"Only sounds and videos have words."}"#)])
        await refused.load()
        #expect(refused.state == .failed("Only sounds and videos have words."))
    }
}
