import Foundation
import Testing
@testable import FondationKit

@MainActor
struct DeclarativeRefreshTests {
    /// Answers in order (the last one repeats) and records the waits; stops the loop after `limit` waits.
    @MainActor final class Bench {
        let model = DeclarativeSurfaceModel(store: nil, extensionId: "dev.fondation.echo", contributionId: "main")
        var answers: [(Int, String)]
        var requests = 0
        var waits: [Duration] = []
        var limit = 1
        struct Stop: Error {}

        init(_ answers: [(Int, String)]) {
            self.answers = answers
            model.send = { [unowned self] req in
                let (code, text) = answers[min(requests, answers.count - 1)]
                requests += 1
                if code == 0 { throw URLError(.cannotConnectToHost) }
                return (Data(#"{"type":"text","text":"\#(text)"}"#.utf8),
                        HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
            }
        }

        func run(every seconds: Int?, waits limit: Int = 1) async {
            self.limit = limit
            waits = []
            await model.run(every: seconds) { d in
                self.waits.append(d)
                if self.waits.count >= self.limit { throw Stop() }
            }
        }
    }

    private func text(_ s: String) -> DeclarativeSurfaceModel.Phase { .ready(.text(s, style: nil)) }

    @Test func withoutPeriodRendersOnce() async {
        let b = Bench([(200, "a")])
        await b.run(every: nil)
        #expect(b.requests == 1 && b.waits.isEmpty && b.model.phase == text("a"))
    }

    @Test func rendersAgainAfterEachWait() async {
        let b = Bench([(200, "a"), (200, "b"), (200, "c")])
        await b.run(every: 2, waits: 3)
        #expect(b.requests == 3 && b.model.phase == text("c"))
        #expect(b.waits == [.seconds(2), .seconds(2), .seconds(2)])
    }

    @Test func failureKeepsTheContentAndSpacesTheTries() async {
        let b = Bench([(200, "a"), (0, ""), (502, ""), (0, ""), (0, ""), (0, ""), (200, "b")])
        await b.run(every: 2, waits: 6)
        #expect(b.waits == [2, 4, 8, 16, 30, 30].map { .seconds($0) })
        #expect(b.model.phase == text("a"))
        #expect(b.model.stale == "The Mac is not reachable.")
        // Back on screen: asks at once, and the label goes away.
        await b.run(every: 2)
        #expect(b.requests == 7 && b.model.phase == text("b") && b.model.stale == nil)
        #expect(b.waits == [.seconds(2)])
    }

    @Test func firstFailureShowsTheError() async {
        let b = Bench([(0, "")])
        await b.run(every: 2)
        #expect(b.model.phase == .failed("The Mac is not reachable.") && b.model.stale == nil)
    }

    @Test(arguments: [404, 409, 503])
    func goneExtensionEndsTheRefresh(_ code: Int) async {
        let b = Bench([(200, "a"), (code, "")])
        await b.run(every: 2, waits: 9)
        #expect(b.requests == 2 && b.waits.count == 1)
        #expect(b.model.phase == .failed(DeclarativeSurfaceModel.message(code)))
    }

    /// Turned off then on again from another device: the open screen comes back by itself.
    @Test func goneExtensionIsLookedForAgain() async {
        let b = Bench([(200, "a"), (409, ""), (409, ""), (200, "b")])
        var log: [String] = []
        await b.model.runWhileShown(every: 2) { d in
            log.append("\(d.components.seconds)")
            if b.model.phase == text("b") { throw Bench.Stop() }
        } gone: {
            log.append("gone")
        }
        #expect(log.prefix(6) == ["2", "gone", "30", "gone", "30", "2"])
        #expect(b.requests == 4 && b.model.phase == text("b"))
    }

    @Test func periodHasAFloorAndACeiling() {
        #expect(DeclarativeSurfaceModel.delay(base: 0, failures: 0) == .seconds(1))
        #expect(DeclarativeSurfaceModel.delay(base: -4, failures: 1) == .seconds(2))
        #expect(DeclarativeSurfaceModel.delay(base: 2, failures: 900) == .seconds(30))
        // A slow surface never speeds up because it fails.
        #expect(DeclarativeSurfaceModel.delay(base: 60, failures: 3) == .seconds(60))
    }

    /// A render asked before an action answers after it: the action's screen stays.
    @Test func renderOlderThanAnActionIsIgnored() async {
        let model = DeclarativeSurfaceModel(store: nil, extensionId: "dev.fondation.echo", contributionId: "main")
        var release: CheckedContinuation<Void, Never>?
        func answer(_ req: URLRequest, _ body: String) -> (Data, URLResponse) {
            (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        model.send = { req in
            if req.httpMethod == "POST" { return answer(req, #"{"ui":{"type":"text","text":"new"}}"#) }
            await withCheckedContinuation { release = $0 }
            return answer(req, #"{"type":"text","text":"old"}"#)
        }
        let render = Task { await model.load() }
        while release == nil { await Task.yield() }
        await model.invoke("ping", values: [:])
        release?.resume()
        #expect(await render.value == .ignored)
        #expect(model.phase == text("new"))
    }

    @Test func cancelledRenderChangesNothing() async {
        let b = Bench([(200, "a"), (0, "")])
        await b.run(every: nil)
        let t = Task { await b.model.run(every: 2) }
        t.cancel()
        await t.value
        #expect(b.model.phase == text("a") && b.model.stale == nil)
    }
}
