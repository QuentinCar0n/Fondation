import Foundation
import Testing
@testable import FondationKit

/// DaemonClient (audit ARC3): the credential, the default timeout, one retry after a 401 and the
/// transport error turned into a readable reason.
@Suite(.serialized)
struct DaemonClientTests {
    final class Auth: DaemonRequestAuthorizer, @unchecked Sendable {
        let lock = NSLock()
        var token = "first"
        var retries = 0
        func authorize(_ request: inout URLRequest) {
            guard request.url?.host == "127.0.0.1" else { return }
            let t = lock.withLock { token }
            request.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        }
        func retryAfterUnauthorized(_ url: URL) -> Bool {
            guard url.host == "127.0.0.1" else { return false }
            lock.withLock { retries += 1; token = "second" }
            return true
        }
    }

    final class Stub: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var seen: [(auth: String?, timeout: TimeInterval)] = []
        nonisolated(unsafe) static var accept = "second"
        static let lock = NSLock()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let auth = request.value(forHTTPHeaderField: "Authorization")
            let code = Self.lock.withLock { () -> Int in
                Self.seen.append((auth, request.timeoutInterval))
                return auth == "Bearer \(Self.accept)" ? 200 : 401
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"error":"nope"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    func stubSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Stub.self]
        return URLSession(configuration: cfg)
    }

    @Test func readsGetTheTokenTheShortTimeoutAndOneRetryAfter401() async throws {
        Stub.lock.withLock { Stub.seen = []; Stub.accept = "second" }
        let client = DaemonClient()
        let auth = Auth()
        client.setAuthorizer(auth)
        let (_, resp) = try await client.data(from: URL(string: "http://127.0.0.1:7433/api/shell")!, via: stubSession())
        #expect(DaemonClient.status(resp) == 200)
        let seen = Stub.lock.withLock { Stub.seen }
        #expect(seen.map(\.auth) == ["Bearer first", "Bearer second"])
        #expect(seen.allSatisfy { $0.timeout == DaemonClient.defaultTimeout })
        #expect(auth.retries == 1)
    }

    @Test func writesKeepTheirTimeoutAndExternalHostsGetNoToken() async throws {
        Stub.lock.withLock { Stub.seen = []; Stub.accept = "none" }
        let client = DaemonClient()
        client.setAuthorizer(Auth())
        var post = URLRequest(url: URL(string: "http://127.0.0.1:7433/api/dispatch")!)
        post.httpMethod = "POST"
        _ = try await client.data(for: post, via: stubSession())
        #expect(Stub.lock.withLock { Stub.seen.first?.timeout } == 60)
        Stub.lock.withLock { Stub.seen = [] }
        _ = try await client.data(from: URL(string: "https://example.com/x")!, via: stubSession())
        #expect(Stub.lock.withLock { Stub.seen.map(\.auth) } == [nil])
    }

    @Test func checkedDataAndTransportFailuresCarryTheReason() async {
        Stub.lock.withLock { Stub.seen = []; Stub.accept = "none" }
        let client = DaemonClient()
        do {
            _ = try await client.checkedData(for: URLRequest(url: URL(string: "https://example.com/x")!), via: stubSession())
            Issue.record("expected an error")
        } catch {
            #expect(error == .status(401, "nope") || error == .unauthorized)
        }
        let body = DaemonClient.errorBody(URLError(.cannotConnectToHost))
        #expect(DaemonClient.errorText(body) == "Could not reach the server (Fondation is not running).")
    }
}
