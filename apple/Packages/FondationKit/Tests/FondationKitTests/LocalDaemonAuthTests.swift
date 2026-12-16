import Foundation
import Testing
@testable import FondationKit

/// The local daemon's API token (final review I11): sent only to the registered loopback
/// daemon, never to a remote one or a Fondation Connect tunnel (loopback, other port); after a
/// 401 it is read again and the request is retried once.
@MainActor
struct LocalDaemonAuthTests {
    let local = URL(string: "http://127.0.0.1:7480")!
    let tunnel = URL(string: "http://127.0.0.1:54321")!
    let remote = URL(string: "http://studio.tail1234.ts.net:7480")!

    /// A data directory holding `token`, registered for `local`.
    func registered(_ token: String?) throws -> (LocalDaemonAuth, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lda-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let token { try Data("\(token)\n".utf8).write(to: dir.appendingPathComponent("api-token")) }
        let auth = LocalDaemonAuth()
        let base = local
        auth.setProvider { LocalDaemonRegistration(baseURL: base, dataDirectory: dir) }
        return (auth, dir)
    }

    @Test func headerOnlyForTheRegisteredLoopbackDaemon() throws {
        let (auth, _) = try registered("t0k3n")
        #expect(auth.headerValue(for: local.appendingPathComponent("api/bots")) == "Bearer t0k3n")
        #expect(auth.headerValue(for: URL(string: "http://localhost:7480/api/dispatch")!) == "Bearer t0k3n")
        #expect(auth.headerValue(for: tunnel.appendingPathComponent("api/bots")) == nil)
        #expect(auth.headerValue(for: remote.appendingPathComponent("api/bots")) == nil)
        var req = URLRequest(url: tunnel.appendingPathComponent("api/dispatch"))
        auth.authorize(&req)
        #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func noHeaderWithoutTokenOrRegistration() throws {
        let (auth, _) = try registered(nil)
        #expect(auth.headerValue(for: local) == nil)
        #expect(LocalDaemonAuth().headerValue(for: local) == nil)
        // A registration on a remote host never gets the token.
        let dir = FileManager.default.temporaryDirectory
        let remoteAuth = LocalDaemonAuth()
        let base = remote
        remoteAuth.setProvider { LocalDaemonRegistration(baseURL: base, dataDirectory: dir) }
        #expect(remoteAuth.headerValue(for: remote) == nil)
    }

    @Test func storeSessionCarriesTheHeaderOnlyForTheLocalDaemon() throws {
        let (auth, _) = try registered("t0k3n")
        func header(_ base: URL) -> String? {
            FondationStoreViewModel(baseURL: base, localAuth: auth).session.configuration
                .httpAdditionalHeaders?["Authorization"] as? String
        }
        #expect(header(local) == "Bearer t0k3n")
        #expect(header(tunnel) == nil)
        #expect(header(remote) == nil)
    }

    @Test func unauthorizedRereadsTheTokenAndRetriesOnce() async throws {
        let (auth, dir) = try registered("old")
        var sent: [String?] = []
        let req = URLRequest(url: local.appendingPathComponent("api/bots/b1/resume"))
        let (_, resp) = try await auth.send(req) { r in
            sent.append(r.value(forHTTPHeaderField: "Authorization"))
            // The daemon has a new token: the first answer is 401.
            if sent.count == 1 { try Data("new".utf8).write(to: dir.appendingPathComponent("api-token")) }
            return (Data(), Self.response(r, sent.count == 1 ? 401 : 200))
        }
        #expect(sent == ["Bearer old", "Bearer new"])
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
    }

    @Test func secondUnauthorizedIsReturnedAsIs() async throws {
        let (auth, _) = try registered("t0k3n")
        var calls = 0
        let refusal = Data("This bot action needs the Fondation API token (Authorization: Bearer), even on this Mac.".utf8)
        let (data, resp) = try await auth.send(URLRequest(url: local.appendingPathComponent("api/dispatch"))) { r in
            calls += 1
            return (refusal, Self.response(r, 401))
        }
        #expect(calls == 2)
        #expect((resp as? HTTPURLResponse)?.statusCode == 401)
        #expect(data == refusal)
    }

    @Test func unauthorizedFromAnotherDaemonIsNotRetried() async throws {
        let (auth, _) = try registered("t0k3n")
        for base in [tunnel, remote] {
            var calls = 0
            var headers: [String?] = []
            _ = try await auth.send(URLRequest(url: base.appendingPathComponent("api/bots"))) { r in
                calls += 1
                headers.append(r.value(forHTTPHeaderField: "Authorization"))
                return (Data(), Self.response(r, 401))
            }
            #expect(calls == 1)
            #expect(headers == [nil])
        }
    }

    /// `FONDATION_DAEMON_URL` daemon: `FONDATION_DAEMON_TOKEN_FILE` first, else
    /// `FONDATION_DAEMON_DATA_DIR`'s `api-token`, else nothing; still loopback only.
    @Test func explicitDaemonTokenComesFromItsEnvironment() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lda-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("from-dir".utf8).write(to: dir.appendingPathComponent("api-token"))
        let file = dir.appendingPathComponent("other-token")
        try Data("from-file".utf8).write(to: file)
        func header(_ base: URL, _ env: [String: String]) -> String? {
            let auth = LocalDaemonAuth()
            let reg = LocalDaemonRegistration.explicit(baseURL: base, environment: env)
            auth.setProvider { reg }
            return auth.headerValue(for: base.appendingPathComponent("api/bots"))
        }
        let both = ["FONDATION_DAEMON_TOKEN_FILE": file.path, "FONDATION_DAEMON_DATA_DIR": dir.path]
        #expect(header(local, both) == "Bearer from-file")
        #expect(header(local, ["FONDATION_DAEMON_DATA_DIR": dir.path]) == "Bearer from-dir")
        #expect(header(local, [:]) == nil)
        #expect(LocalDaemonRegistration.explicit(baseURL: local, environment: [:]) == nil)
        #expect(header(remote, both) == nil)
    }

    static func response(_ r: URLRequest, _ code: Int) -> URLResponse {
        HTTPURLResponse(url: r.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
    }
}
