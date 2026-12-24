import Foundation
import Testing
@testable import FondationKit

/// Issue #22: a title is written by the model of the daemon on every device, a failure is told, and
/// the title setting is never replaced by the default of a failed read.
@MainActor
@Suite(.serialized) struct TitleGenerationTests {
    private func store() -> FondationStoreViewModel {
        let s = FondationStoreViewModel(baseURL: URL(string: "http://titles.stub")!)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [TitleStub.self]
        s.session = URLSession(configuration: cfg)
        return s
    }

    @Test func regenerateAsksTheDaemonOnceAndTellsWhatFailed() async throws {
        TitleStub.reset(#"{"done":[{"thread_id":"a","title":"Fix login"}],"failures":[{"thread_id":"b","message":"The title could not be generated. The chat keeps its title."}]}"#)
        let r = await store().regenerateThreadTitles(["a", "b"])
        #expect(r.done == ["a"])
        #expect(r.failures == ["b": "The title could not be generated. The chat keeps its title."])
        #expect(TitleStub.asked("/api/threads/regenerate-titles") == 1)
        #expect(TitleStub.asked("/api/dispatch") == 0, "a rename would mark the chat as named by hand")
    }

    @Test func aFailedReadIsNotTheDefaultSetting() {
        let saved = Data(#"{"instance_id":"codex-work","model":"gpt-6-luna","instructions":"Lead with the subject"}"#.utf8)
        #expect(TitleGenerationSetting.read(code: 200, data: saved)?.instructions == "Lead with the subject")
        #expect(TitleGenerationSetting.read(code: 404, data: Data()) == TitleGenerationSetting())
        for code in [0, 401, 403, 500, 503] {
            #expect(TitleGenerationSetting.read(code: code, data: Data()) == nil, "\(code)")
        }
        #expect(TitleGenerationSetting.read(code: 200, data: Data("<html>".utf8)) == nil)
    }

    /// No daemon answers on this port: nothing is changed on top of a guess.
    @Test func aChangeWithoutTheSavedValueSavesNothing() async {
        let s = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
        var asked = false
        let saved = await s.changeTitleGenerationSetting { _ in asked = true }
        #expect(saved == nil && !asked)
    }
}

final class TitleStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var answer = Data()
    nonisolated(unsafe) private static var paths: [String] = []
    private static let lock = NSLock()

    static func reset(_ json: String) { lock.withLock { answer = Data(json.utf8); paths = [] } }
    static func asked(_ path: String) -> Int { lock.withLock { paths.filter { $0 == path }.count } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        let bulk = path == "/api/threads/regenerate-titles"
        let body = Self.lock.withLock { Self.paths.append(path); return bulk ? Self.answer : Data() }
        let resp = HTTPURLResponse(url: request.url!, statusCode: bulk ? 200 : 404, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
