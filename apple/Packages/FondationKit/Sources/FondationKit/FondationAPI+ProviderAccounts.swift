import Foundation

/// Why an account call failed, with the daemon's message when it sent one.
public struct ProviderAccountError: Error, LocalizedError, Sendable, Equatable {
    public var status: Int
    public var message: String
    /// Items whose own copy a reshare would replace (409): ask, then send `confirmReshare`.
    public var needsConfirmation: [String]
    public var errorDescription: String? { message }
}

/// Claude and Codex accounts (`/api/accounts`).
@MainActor
public extension FondationStoreViewModel {
    private func accountsRequest(_ path: String, method: String, body: [String: Any]? = nil) async throws -> Data {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 30
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await daemonData(for: req, via: DaemonClient.shared.session)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let text = (obj?["error"] as? String) ?? (obj?["message"] as? String)
                ?? String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 }
                ?? "HTTP \(status)"
            throw ProviderAccountError(status: status, message: text,
                                       needsConfirmation: obj?["needs_confirmation"] as? [String] ?? [])
        }
        return data
    }

    /// The account list. `check` repairs links and reports what it could not fix.
    func listProviderAccounts(check: Bool = false) async throws -> [ProviderAccount] {
        let data = try await accountsRequest(check ? "api/accounts?check=1" : "api/accounts", method: "GET")
        let list = try JSONDecoder().decode([ProviderAccount].self, from: data)
        providerAccounts = list
        return list
    }

    /// Reads the list again; a failure keeps the one shown.
    public func refreshProviderAccounts() async {
        _ = try? await listProviderAccounts()
    }

    @discardableResult
    func createProviderAccount(provider: String, label: String, color: String? = nil, shared: [String]? = nil) async throws -> ProviderAccount {
        var body: [String: Any] = ["provider": provider, "label": label]
        if let color { body["color"] = color }
        if let shared { body["shared"] = shared }
        let a = try JSONDecoder().decode(ProviderAccount.self, from: try await accountsRequest("api/accounts", method: "POST", body: body))
        await refreshProviderAccounts()
        return a
    }

    @discardableResult
    func updateProviderAccount(id: String, label: String? = nil, color: String? = nil, shared: [String]? = nil, confirmReshare: Bool = false) async throws -> ProviderAccount {
        var body: [String: Any] = [:]
        if let label { body["label"] = label }
        if let color { body["color"] = color }
        if let shared { body["shared"] = shared }
        if confirmReshare { body["confirm_reshare"] = true }
        let a = try JSONDecoder().decode(ProviderAccount.self, from: try await accountsRequest("api/accounts/\(id)", method: "PATCH", body: body))
        await refreshProviderAccounts()
        return a
    }

    func deleteProviderAccount(id: String) async throws {
        _ = try await accountsRequest("api/accounts/\(id)", method: "DELETE")
        await refreshProviderAccounts()
        await refreshProviders()
    }

    /// The shell command that signs the account in (run in Terminal on the Mac).
    func providerAccountLoginCommand(id: String) async throws -> String {
        let data = try await accountsRequest("api/accounts/\(id)/login", method: "POST", body: [:])
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let cmd = obj?["command"] as? String else {
            throw ProviderAccountError(status: 0, message: "The daemon sent no sign-in command.", needsConfirmation: [])
        }
        return cmd
    }

    /// Resumes a thread paused on a usage limit with another account.
    func continueThread(threadId: String, accountId: String) async throws {
        _ = try await accountsRequest("api/threads/\(threadId)/continue-with", method: "POST", body: ["account_id": accountId])
    }
}
