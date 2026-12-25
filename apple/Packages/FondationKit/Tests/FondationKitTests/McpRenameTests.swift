import Foundation
import Testing
@testable import FondationKit

/// Renaming an MCP server asks the daemon for one step, and never saves the new name next to the
/// old one, against a made-up daemon.
@MainActor
@Suite(.serialized)
struct McpRenameTests {
    private let manuals = McpServerConfig(name: "manuals", transport: "http", commandOrUrl: "https://example.test/mcp", args: [], enabled: true)

    private func rename(_ answer: (Int, String)?) async -> (said: String?, sent: [String], store: FondationStoreViewModel) {
        let (base, daemon) = CentralMemoryPageTests.daemon { method, path in
            if method == "PUT" { return answer }
            return path == "/api/mcp-servers"
                ? (200, #"[{"name":"manuals","transport":"http","command_or_url":"https://example.test/mcp"}]"#) : (404, "")
        }
        let store = FondationStoreViewModel(baseURL: base)
        store.session = MemoryStub.session
        let said = await store.renameMcpServer("docs", to: manuals)
        return (said, daemon.requests, store)
    }

    @Test func aRenameIsOneRequestAndTheListFollows() async {
        let r = await rename((200, #"{"saved":"manuals"}"#))
        #expect(r.said == nil)
        #expect(r.sent.first == "PUT /api/mcp-servers/docs")
        #expect(r.store.mcpServers.map(\.name) == ["manuals"])
    }

    @Test func aRefusalSaysWhy() async {
        let r = await rename((409, #"{"server":"docs","detail":"Fondation already has a server with this name."}"#))
        #expect(r.said == "Fondation already has a server with this name.")
    }

    @Test func anOlderDaemonIsNamedAndGetsNoSecondServer() async {
        let r = await rename((405, ""))
        #expect(r.said == "Update Fondation on this environment to rename a server.")
        #expect(!r.sent.contains { $0.hasPrefix("POST") })
    }

    /// The Edit window says "Saved" only for what the daemon keeps.
    @Test func secretsBelongToTheAddressTheyWereMadeFor() {
        func server(_ address: String, transport: String = "http", client: String = "c1", issuer: String? = nil) -> McpServerConfig {
            McpServerConfig(name: "docs", transport: transport, commandOrUrl: address, args: [], enabled: true,
                            oauth: McpServerOAuth(clientId: client, clientSecret: "", issuer: issuer, tokenEndpoint: nil, clientSecretSaved: true))
        }
        let docs = server("https://example.test/mcp")
        for same in ["https://example.test/other", " https://EXAMPLE.test:443/mcp"] {
            #expect(docs.keepsSecrets(in: server(same)) && docs.keepsClientSecret(in: server(same)))
        }
        for other in ["https://example.test:8443/mcp", "http://example.test/mcp", "https://other.test/mcp", ""] {
            #expect(!docs.keepsSecrets(in: server(other)) && !docs.keepsClientSecret(in: server(other)))
        }
        #expect(!docs.keepsSecrets(in: server("npx", transport: "stdio")))
        #expect(server("npx", transport: "stdio").keepsSecrets(in: server("uvx", transport: "stdio")))
        #expect(!docs.keepsClientSecret(in: server("https://example.test/mcp", client: "c2")))
        let withIssuer = server("https://example.test/mcp", issuer: "https://auth.test")
        #expect(withIssuer.keepsClientSecret(in: server("https://other.test/mcp", issuer: "https://auth.test")))
        #expect(!withIssuer.keepsClientSecret(in: server("https://example.test/mcp", issuer: "https://auth2.test")))
    }

    @Test func noAnswerIsSaid() async {
        let r = await rename(nil)
        #expect(r.said == "Couldn't reach this environment.")
    }
}
