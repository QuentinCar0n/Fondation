import Foundation
import Testing
@testable import FondationKit

/// The Memory page against a made-up daemon (#15): what it asks, and what it says when the Mac
/// refuses, does not answer, or is another one.
@MainActor
@Suite(.serialized)
struct CentralMemoryPageTests {
    nonisolated static let memory = #"{"id":"m1","scope":"user","text":"Staging deploys on Friday.","source":"user","validFrom":1}"#

    nonisolated static func list(_ memories: String = memory, more: String = "") -> String {
        #"{"memories":[\#(memories)],"counts":{"active":1,"pending":0},"projects":{},"config":{"inject":true,"budgetTokens":1500,"extract":true}\#(more)}"#
    }

    static func daemon(_ answer: @escaping @Sendable (String, String) -> (Int, String)?) -> (URL, MemoryStub.Daemon) {
        let d = MemoryStub.Daemon(answer: answer)
        MemoryStub.daemons.withLock { $0[d.host] = d }
        return (URL(string: "http://\(d.host)")!, d)
    }

    @Test func aSearchKeepsItsSigns() async throws {
        let (base, daemon) = Self.daemon { _, _ in (200, Self.list()) }
        let m = CentralMemoryModel(session: MemoryStub.session)
        m.query = "R&D + CI=on"
        await m.load(base)
        let asked = try #require(daemon.requests.first { $0.contains("&q=") })
        #expect(asked.hasSuffix("&q=R%26D%20%2B%20CI%3Don"))
    }

    @Test func aRefusedDeletionSaysWhy() async {
        let (base, _) = Self.daemon { method, _ in method == "DELETE" ? (500, #"{"error":"The disk is full."}"#) : (200, Self.list()) }
        let m = CentralMemoryModel(session: MemoryStub.session)
        await m.load(base)
        guard let first = m.memories.first else { Issue.record("no list"); return }
        await m.delete(first)
        #expect(m.error == "The disk is full.")
        #expect(m.memories.count == 1)
    }

    @Test func aRefusedApprovalSaysWhy() async {
        let (base, _) = Self.daemon { method, _ in method == "POST" ? (500, #"{"error":"The disk is full."}"#) : (200, Self.list()) }
        let m = CentralMemoryModel(session: MemoryStub.session)
        await m.load(base)
        guard let first = m.memories.first else { Issue.record("no list"); return }
        await m.approve(first)
        #expect(m.error == "The disk is full.")
    }

    @Test func anotherMacNeverShowsTheMemoriesOfTheFirst() async {
        let (first, _) = Self.daemon { _, _ in (200, Self.list()) }
        let (asleep, _) = Self.daemon { _, _ in nil }
        let m = CentralMemoryModel(session: MemoryStub.session)
        await m.load(first)
        #expect(m.memories.count == 1)
        await m.load(asleep)
        #expect(m.memories.isEmpty)
        #expect(m.activeCount == 0)
    }

    @Test func hiddenMemoriesHaveTheirOwnList() async {
        let old = #"{"id":"h1","scope":"user","text":"The demo is on Friday","validFrom":1,"hiddenAt":5}"#
        let (base, _) = Self.daemon { _, path in (200, Self.list(path.contains("hidden=true") ? old : Self.memory)) }
        let m = CentralMemoryModel(session: MemoryStub.session)
        await m.load(base)
        #expect(m.hidden.map(\.id) == ["h1"])
    }
}

final class MemoryStub: URLProtocol, @unchecked Sendable {
    final class Daemon: @unchecked Sendable {
        let host = "memory-\(UUID().uuidString.lowercased()).test"
        let answer: @Sendable (String, String) -> (Int, String)?
        private let lock = NSLock()
        private var asked: [String] = []
        init(answer: @escaping @Sendable (String, String) -> (Int, String)?) { self.answer = answer }
        /// « GET /api/memories?… », in order.
        var requests: [String] { lock.withLock { asked } }
        func note(_ line: String) { lock.withLock { asked.append(line) } }
    }

    struct Daemons: @unchecked Sendable {
        private let lock = NSLock()
        private final class Box { var map: [String: Daemon] = [:] }
        private let box = Box()
        func withLock<T>(_ work: (inout [String: Daemon]) -> T) -> T { lock.withLock { work(&box.map) } }
    }

    static let daemons = Daemons()
    static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MemoryStub.self]
        return URLSession(configuration: cfg)
    }()

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasPrefix("memory-") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let daemon = Self.daemons.withLock({ $0[url.host ?? ""] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let method = request.httpMethod ?? "GET"
        let query = url.query(percentEncoded: true).map { "?\($0)" } ?? ""
        daemon.note("\(method) \(url.path)\(query)")
        guard let (status, body) = daemon.answer(method, url.path + query) else {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
