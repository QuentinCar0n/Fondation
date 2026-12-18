import Foundation

// Pairing with a daemon through a link, the scopes it grants this connection, and the state after
// the Mac removed this device (see `PairedClientAuth.swift`).

extension FondationStoreViewModel {
    public static let deviceRemovedMessage = "This device was removed from the Mac. Pair it again."

    /// Scopes of this connection (`orchestration:operate` form): what the daemon said for the
    /// current base URL, else what it granted this device's token when it paired. Nil when
    /// unknown (an older daemon, or not asked yet): every action stays available, the daemon
    /// still refuses what it does not allow.
    public var grantedScopes: Set<String>? {
        if let f = fetchedScopes, f.base == baseURL.absoluteString { return f.scopes }
        return localAuth.clientTokens.scopes(for: baseURL)
    }

    /// The connection may send messages, answer approvals and change threads.
    public var canOperateThreads: Bool { grantedScopes?.contains("orchestration:operate") ?? true }

    /// Asks the daemon what this connection may do (`GET /api/connection/scopes`).
    public func refreshGrantedScopes() async {
        let base = baseURL
        let req = URLRequest(url: base.appendingPathComponent("api/connection/scopes"))
        guard let (data, resp) = try? await daemonData(for: req) else { return }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if clientTokenRefused(status: status) { return }
        struct Answer: Decodable { let scopes: [String] }
        guard status == 200, base == baseURL,
              let a = FondationLog.attempt(.pairing, "scopes.decode", { try JSONDecoder().decode(Answer.self, from: data) }) else { return }
        fetchedScopes = (base.absoluteString, Set(a.scopes))
    }

    /// Parses a `fondation://pair?env=&endpoint=&pk=#secret=` link and, when it is complete,
    /// pairs with its daemon and connects (`pair(with:)`). False for an invalid or truncated link
    /// (`pairingNotice` says so); the pairing itself then runs in the background.
    @discardableResult
    public func applyPairingURI(_ uri: String) -> Bool {
        guard let link = PairingLink.parse(uri) else {
            pairingNotice = "This pairing link is incomplete. Copy the whole link from the Mac, or scan its QR code."
            return false
        }
        pairingNotice = nil
        Task { await pair(with: link) }
        return true
    }

    /// Redeems the link's one-time ticket for this device's own token, keeps it for the link's
    /// endpoint, then connects there. A daemon from before client tokens is connected to as
    /// before; a refused ticket leaves the connection as it was and says why.
    @discardableResult
    public func pair(with link: PairingLink) async -> Bool {
        let result = await PairingExchange.redeem(link, onPending: { code in
            await MainActor.run { self.pairingApprovalCode = code }
        })
        pairingApprovalCode = nil
        switch result {
        case .success(let entry):
            localAuth.clientTokens.save(entry, for: link.endpoint)
            fetchedScopes = (link.endpoint.absoluteString, Set(entry.scopes))
        case .failure(.unsupported):
            break
        case .failure(.pending):
            pairingNotice = "The Mac did not answer the approval request. Try again."
            return false
        case .failure(.refused(let message)), .failure(.failed(let message)):
            pairingNotice = message
            return false
        }
        pairingNotice = nil
        // Same endpoint paired again (other scopes): the session must carry the new token.
        applyLocalAuth()
        Self.diagnostic?("[store] paired, connecting to the link's daemon")
        reconnect(to: link.endpoint)
        return true
    }

    /// A 401 to this device's client token: the Mac removed it. The token is forgotten, the
    /// sync stops (it would only be refused again) and `pairingNotice` asks to pair again.
    func clientTokenRefused(status: Int) -> Bool {
        guard status == 401, localAuth.clientTokens.remove(for: baseURL) else { return false }
        fetchedScopes = nil
        pairingNotice = Self.deviceRemovedMessage
        lastError = Self.deviceRemovedMessage
        isConnected = false
        hasAttemptedConnection = true
        stopSync()
        applyLocalAuth()
        Self.diagnostic?("[store] client token refused: device removed on the Mac")
        return true
    }
}

/// A device paired with this daemon through a link (`GET /api/pair/clients`).
public struct PairedClient: Decodable, Identifiable, Sendable, Equatable {
    public let id: String
    public let label: String
    public let scopes: [String]
    public let createdAtMs: Int64
    public let lastUsedMs: Int64?

    enum CodingKeys: String, CodingKey {
        case id, label, scopes
        case createdAtMs = "created_at_ms"
        case lastUsedMs = "last_used_ms"
    }

    public init(id: String, label: String, scopes: [String], createdAtMs: Int64, lastUsedMs: Int64?) {
        self.id = id
        self.label = label
        self.scopes = scopes
        self.createdAtMs = createdAtMs
        self.lastUsedMs = lastUsedMs
    }

    /// "Full access", "Read only" or the number of permissions.
    public var accessSummary: String {
        if scopes.contains("orchestration:operate") && scopes.contains("settings:write") && scopes.contains("access:write") {
            return "Full access"
        }
        if !scopes.contains("orchestration:operate") { return "Read only" }
        return "\(scopes.count) permissions"
    }
}

extension FondationStoreViewModel {
    /// Devices paired with the connected daemon. Nil when it could not be read (an older daemon,
    /// or a connection that may not manage pairing).
    public func fetchPairedClients() async -> [PairedClient]? {
        let req = URLRequest(url: baseURL.appendingPathComponent("api/pair/clients"))
        guard let (data, resp) = try? await daemonData(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        struct Answer: Decodable { let clients: [PairedClient] }
        return FondationLog.attempt(.pairing, "paired_clients.decode") { try JSONDecoder().decode(Answer.self, from: data) }?.clients
    }

    /// Revokes a paired device: its next request is refused and it must pair again.
    public func revokePairedClient(_ id: String) async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/pair/clients").appendingPathComponent(id))
        req.httpMethod = "DELETE"
        guard let (_, resp) = try? await daemonData(for: req) else { return false }
        let ok = (resp as? HTTPURLResponse)?.statusCode == 200
        if !ok { FondationLog.problem(.pairing, "paired_clients.revoke", "HTTP \(DaemonClient.status(resp))") }
        return ok
    }
}
