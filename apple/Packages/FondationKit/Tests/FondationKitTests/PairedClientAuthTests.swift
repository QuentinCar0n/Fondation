import Foundation
import Testing
@testable import FondationKit

/// Pairing links redeemed for a client token of this device (security gap A4): the link is parsed
/// strictly, the token goes to its own endpoint only and wins over the local API token there, its
/// scopes drive what the app offers, and a 401 to it means the Mac removed the device.
@MainActor
struct PairedClientAuthTests {
    let endpoint = URL(string: "http://127.0.0.1:47930")!
    let link = "fondation://pair?env=env_01&endpoint=http://127.0.0.1:47930&pk=abc#secret=tkt_0123"

    func tokens() -> PairedClientTokens { PairedClientTokens(storage: InMemoryClientTokenStorage()) }

    func entry(_ scopes: [String]) -> PairedClientTokens.Entry {
        .init(token: "fct_\(String(repeating: "a", count: 64))", clientId: "cli_1", label: "e2e-iphone", scopes: scopes)
    }

    @Test func linksAreParsedStrictly() {
        let l = PairingLink.parse("  \(link)\n")
        #expect(l?.environmentId == "env_01")
        #expect(l?.endpoint == endpoint)
        #expect(l?.publicKey == "abc")
        #expect(l?.secret == "tkt_0123")
        // Truncated copies, a missing secret, a foreign scheme: refused.
        #expect(PairingLink.parse("fondation://pair?env=env_01") == nil)
        #expect(PairingLink.parse("fondation://pair?env=env_01&endpoint=http://127.0.0.1:47930&pk=abc") == nil)
        #expect(PairingLink.parse("fondation://pair?env=env_01&endpoint=http://127.0.0.1:47930#secret=") == nil)
        #expect(PairingLink.parse("fondation://pair?env=env_01&endpoint=file:///etc#secret=tkt_1") == nil)
        #expect(PairingLink.parse("https://example.com/pair?env=x#secret=y") == nil)
    }

    @Test func endpointKeysIgnoreCaseAndFillThePort() {
        #expect(PairedClientTokens.endpointKey(URL(string: "HTTP://Mac.local:7433/api/shell")!) == "http://mac.local:7433")
        #expect(PairedClientTokens.endpointKey(URL(string: "https://mac.tail.ts.net/x")!) == "https://mac.tail.ts.net:443")
        #expect(PairedClientTokens.endpointKey(URL(string: "ws://127.0.0.1:47930/ws-json")!) == "http://127.0.0.1:47930")
    }

    @Test func clientTokenGoesToItsEndpointAndWinsOverTheApiToken() throws {
        let store = tokens()
        store.save(entry(["orchestration:read"]), for: endpoint)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pca-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("apitoken\n".utf8).write(to: dir.appendingPathComponent("api-token"))
        let auth = LocalDaemonAuth(clientTokens: store)
        let ep = endpoint
        auth.setProvider { LocalDaemonRegistration(baseURL: ep, dataDirectory: dir) }
        let bearer = "Bearer fct_\(String(repeating: "a", count: 64))"
        #expect(auth.headerValue(for: endpoint.appendingPathComponent("api/shell")) == bearer)
        #expect(auth.headerValue(for: URL(string: "ws://127.0.0.1:47930/ws-json")!) == bearer)
        // Another port of the same host gets neither.
        #expect(auth.headerValue(for: URL(string: "http://127.0.0.1:47940/api/shell")!) == nil)
        // A remote endpoint paired the same way gets its own token, never the API token.
        let remote = URL(string: "http://studio.tail1234.ts.net:7433")!
        #expect(auth.headerValue(for: remote) == nil)
        store.save(entry(AllScopes.list), for: remote)
        #expect(auth.headerValue(for: remote.appendingPathComponent("api/shell")) == bearer)
        // Forgotten: the local API token is back for the registered daemon.
        #expect(store.remove(for: endpoint))
        #expect(auth.headerValue(for: endpoint) == "Bearer apitoken")
        #expect(!store.remove(for: endpoint))
    }

    @Test func aRefusedClientTokenIsNotRetried() async throws {
        let store = tokens()
        store.save(entry(["orchestration:read"]), for: endpoint)
        let auth = LocalDaemonAuth(clientTokens: store)
        var calls = 0
        let url = endpoint.appendingPathComponent("api/shell")
        _ = try await auth.send(URLRequest(url: url)) { req in
            calls += 1
            #expect(req.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer fct_") == true)
            return (Data(), HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
        #expect(calls == 1)
    }

    @Test func exchangeOutcomes() throws {
        let ok = Data(#"{"token":"fct_abc","client_id":"cli_1","label":"phone","scopes":["orchestration:read"]}"#.utf8)
        #expect(try PairingExchange.outcome(status: 200, data: ok).get() == .init(token: "fct_abc", clientId: "cli_1", label: "phone", scopes: ["orchestration:read"]))
        let refused = Data(#"{"error":"This pairing link is invalid, expired or already used."}"#.utf8)
        #expect(PairingExchange.outcome(status: 401, data: refused) == .failure(.refused("This pairing link is invalid, expired or already used.")))
        #expect(PairingExchange.outcome(status: 404, data: Data()) == .failure(.unsupported))
        guard case .failure(.failed) = PairingExchange.outcome(status: 200, data: Data("{}".utf8)) else {
            Issue.record("a malformed answer is a failure")
            return
        }
        let req = PairingExchange.request(for: try #require(PairingLink.parse(link)))
        #expect(req.url == endpoint.appendingPathComponent("api/pair/exchange"))
        #expect(req.httpMethod == "POST")
        #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
        let body = try JSONSerialization.jsonObject(with: try #require(req.httpBody)) as? [String: String]
        #expect(body == ["secret": "tkt_0123"])
    }

    @Test func redeemWaitsWhileTheMacApproves() async throws {
        let parsed = try #require(PairingLink.parse(link))
        let pending = Data(#"{"status":"pending","request_id":"pair_1","verification_code":"123456","expires_ms":1}"#.utf8)
        let ok = Data(#"{"token":"fct_abc","client_id":"cli_1","label":"phone","scopes":["orchestration:read"]}"#.utf8)
        #expect(PairingExchange.outcome(status: 202, data: pending) == .failure(.pending(requestId: "pair_1", code: "123456")))
        let url = endpoint
        let sent = Box<[[String: String]]>([])
        let codes = Box<[String]>([])
        let result = await PairingExchange.redeem(parsed, interval: .milliseconds(1),
                                                  onPending: { codes.value.append($0) }) { req in
            let body = try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: String] ?? [:]
            sent.value.append(body)
            let approved = sent.value.count == 3
            return (approved ? ok : pending,
                    HTTPURLResponse(url: url, statusCode: approved ? 200 : 202, httpVersion: nil, headerFields: nil)!)
        }
        #expect(try result.get().token == "fct_abc")
        #expect(codes.value == ["123456"])
        #expect(sent.value == [["secret": "tkt_0123"],
                               ["secret": "tkt_0123", "request_id": "pair_1"],
                               ["secret": "tkt_0123", "request_id": "pair_1"]])
    }

    @Test func storeFollowsTheTokensScopesAndForgetsARemovedDevice() {
        let store = tokens()
        let vm = FondationStoreViewModel(baseURL: endpoint, localAuth: LocalDaemonAuth(clientTokens: store))
        // No token for this endpoint: unknown, everything offered.
        #expect(vm.grantedScopes == nil)
        #expect(vm.canOperateThreads)
        store.save(entry(["orchestration:read", "terminal:read"]), for: endpoint)
        #expect(vm.grantedScopes == ["orchestration:read", "terminal:read"])
        #expect(!vm.canOperateThreads)
        // What the daemon says for this URL wins; another URL's answer does not count.
        vm.fetchedScopes = ("http://127.0.0.1:47940", ["orchestration:operate"])
        #expect(!vm.canOperateThreads)
        vm.fetchedScopes = (endpoint.absoluteString, ["orchestration:read", "orchestration:operate"])
        #expect(vm.canOperateThreads)
        // A 401 to the token: forgotten, sync stopped, "pair again".
        #expect(!vm.clientTokenRefused(status: 403))
        #expect(vm.clientTokenRefused(status: 401))
        #expect(store.token(for: endpoint) == nil)
        #expect(vm.pairingNotice == FondationStoreViewModel.deviceRemovedMessage)
        #expect(!vm.isConnected)
        #expect(vm.grantedScopes == nil)
        // Without a token a 401 is not this device's removal.
        #expect(!vm.clientTokenRefused(status: 401))
    }

    @Test func invalidLinkSaysSo() {
        let vm = FondationStoreViewModel(baseURL: endpoint, localAuth: LocalDaemonAuth(clientTokens: tokens()))
        #expect(!vm.applyPairingURI("fondation://pair?env=env_01"))
        #expect(vm.pairingNotice != nil)
    }

    @Test func pairedClientSummary() {
        #expect(PairedClient(id: "c", label: "l", scopes: AllScopes.list, createdAtMs: 0, lastUsedMs: nil).accessSummary == "Full access")
        #expect(PairedClient(id: "c", label: "l", scopes: ["orchestration:read"], createdAtMs: 0, lastUsedMs: nil).accessSummary == "Read only")
    }
}

private enum AllScopes {
    static let list = [
        "orchestration:read", "orchestration:operate", "settings:write", "providers:manage", "environment:maintain",
        "preview:operate", "diagnostics:read", "terminal:read", "terminal:operate", "source-control:write",
        "filesystem:read", "filesystem:write", "review:write", "access:read", "access:write",
        "relay:read", "relay:write", "relay:configure",
    ]
}

/// Mutable state shared with a `@Sendable` test closure.
private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
