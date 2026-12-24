import Foundation

// Connexion OAuth d'un serveur MCP HTTP.
// Tout se passe dans le daemon : découverte des métadonnées, enregistrement du client (automatique
// ou « Client registration: Manual »), PKCE, échange du code collé par l'utilisateur ("Address of
// the page your browser opened"), rafraîchissement et révocation. Le daemon garde les jetons et
// ne les renvoie jamais : l'app ne voit que l'état « Signed in / Needs sign-in ».

public struct McpSignInPending: Sendable {
    public let server: String
    public let authorizationURL: URL
}

public enum McpSignInError: LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}

/// État de connexion d'un serveur.
public struct McpSignInState: Codable, Sendable, Equatable {
    public let name: String
    /// "signed-in" | "signed-out" | "no-sign-in" | "unreachable"
    public let signIn: String
    /// "turned-off" | "runs-locally" | "insecure-address" | "uses-headers"
    public let unavailable: String?
    public let signedInAtMs: Int64?

    enum CodingKeys: String, CodingKey {
        case name, unavailable
        case signIn = "sign_in"
        case signedInAtMs = "signed_in_at_ms"
    }
}

extension McpServerConfig {
    /// Whether the daemon keeps the secrets of this server when it is saved as `new`. They belong
    /// to the address they were made for: the same scheme, host and port. Environment variables go
    /// to a program on the machine, so they stay when its command changes.
    public func keepsSecrets(in new: McpServerConfig) -> Bool {
        guard transport == new.transport else { return false }
        return transport != "http" || Self.origin(commandOrUrl) == Self.origin(new.commandOrUrl)
    }

    /// The same for the client secret, which belongs to its issuer. Without an issuer, the address
    /// of the server names it.
    public func keepsClientSecret(in new: McpServerConfig) -> Bool {
        guard let old = oauth, let now = new.oauth, old.clientSecretSaved else { return false }
        return old.clientId == now.clientId && old.issuer ?? "" == now.issuer ?? ""
            && old.tokenEndpoint ?? "" == now.tokenEndpoint ?? ""
            && (keepsSecrets(in: new) || !(now.issuer ?? "").isEmpty)
    }

    private static func origin(_ address: String) -> String {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URLComponents(string: address), let scheme = u.scheme?.lowercased(), let host = u.host?.lowercased() else {
            return address
        }
        return "\(scheme)://\(host):\(u.port ?? (scheme == "https" ? 443 : 80))"
    }
}

extension FondationStoreViewModel {
    private func rawMcpServers() async throws -> [[String: Any]] {
        let (d, _) = try await session.data(from: baseURL.appendingPathComponent("api/mcp-servers"))
        return (try JSONSerialization.jsonObject(with: d) as? [[String: Any]]) ?? []
    }

    private func saveRawMcpServer(_ cfg: [String: Any]) async throws {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/mcp-servers"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: cfg)
        _ = try await session.data(for: req)
    }

    /// POST JSON au daemon ; renvoie le corps décodé, ou le `detail` d'erreur du daemon.
    private func mcpOAuthPost(_ path: String, _ body: [String: Any]) async -> Result<[String: Any], McpSignInError> {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (d, resp) = try? await session.data(for: req), let http = resp as? HTTPURLResponse else {
            return .failure(.message("Couldn't reach this environment."))
        }
        let obj = (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        if http.statusCode == 200 { return .success(obj) }
        return .failure(.message((obj["detail"] as? String) ?? "Something went wrong. Try again."))
    }

    /// "Turn off <server>" : désactive le serveur MCP sans perdre sa configuration.
    public func turnOffMcpServer(_ name: String) async {
        guard var cfg = try? await rawMcpServers().first(where: { $0["name"] as? String == name }) else { return }
        cfg["enabled"] = false
        try? await saveRawMcpServer(cfg)
        await refreshAdminData()
    }

    /// Renames the server `from`: `cfg`, under its new name, takes its place in one step, and the
    /// daemon keeps the secrets and the sign-in. nil when it is done, else what to tell the person.
    public func renameMcpServer(_ from: String, to cfg: McpServerConfig) async -> String? {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/mcp-servers").appendingPathComponent(from))
        req.httpMethod = "PUT"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(cfg)
        guard let (d, resp) = try? await daemonData(for: req), let http = resp as? HTTPURLResponse else {
            return "Couldn't reach this environment."
        }
        await refreshAdminData()
        if http.statusCode == 200 { return nil }
        // A daemon of an older version has no such route. Saving the new name there would leave
        // two servers, and the new one without its secrets.
        if http.statusCode == 405 { return "Update Fondation on this environment to rename a server." }
        let said = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["detail"] as? String
        return said ?? "Something went wrong. Try again."
    }

    /// Étape 1 : adresse de la page d'autorisation à ouvrir dans le navigateur.
    public func mcpSignInStart(server name: String) async -> Result<McpSignInPending, McpSignInError> {
        switch await mcpOAuthPost("api/mcp-oauth/sign-in/start", ["server": name]) {
        case .failure(let e): return .failure(e)
        case .success(let obj):
            guard let raw = obj["authorization_url"] as? String, let url = URL(string: raw) else {
                return .failure(.message("Couldn't find how to sign in to \(name)."))
            }
            return .success(McpSignInPending(server: name, authorizationURL: url))
        }
    }

    /// Étape 2 : l'adresse collée porte le code ; le daemon l'échange et garde le jeton.
    public func mcpSignInComplete(_ pending: McpSignInPending, callback: String) async -> Result<Void, McpSignInError> {
        let address = callback.trimmingCharacters(in: .whitespacesAndNewlines)
        switch await mcpOAuthPost("api/mcp-oauth/sign-in/complete", ["server": pending.server, "callback_url": address]) {
        case .failure(let e): return .failure(e)
        case .success:
            await refreshMcpSignIns()
            return .success(())
        }
    }

    /// « Sign out » : le daemon révoque les jetons quand le serveur le permet, puis les oublie.
    public func mcpSignOut(server name: String) async -> Result<Void, McpSignInError> {
        let r = await mcpOAuthPost("api/mcp-oauth/sign-out", ["server": name])
        await refreshMcpSignIns()
        return r.map { _ in () }
    }

    /// « Check again » : interroge à nouveau le serveur (rafraîchit le jeton s'il expire).
    public func mcpCheckSignIn(server name: String) async -> McpSignInState? {
        guard case .success(let obj) = await mcpOAuthPost("api/mcp-oauth/check", ["server": name]),
              let d = try? JSONSerialization.data(withJSONObject: obj),
              let st = try? JSONDecoder().decode(McpSignInState.self, from: d) else { return nil }
        mcpSignIns[name] = st
        return st
    }

    /// États de connexion de tous les serveurs configurés.
    public func refreshMcpSignIns() async {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/mcp-oauth/servers"))
        req.timeoutInterval = 30
        struct List: Decodable { let servers: [McpSignInState] }
        guard let (d, _) = try? await session.data(for: req),
              let list = try? JSONDecoder().decode(List.self, from: d) else { return }
        mcpSignIns = Dictionary(list.servers.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    }
}
