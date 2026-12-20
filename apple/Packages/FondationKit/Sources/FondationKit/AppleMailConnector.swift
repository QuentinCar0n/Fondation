import Foundation
import Observation

// Apple Mail connector (docs/specs/2026-12-20-apple-mail.md). The daemon owns it: Fondation
// Computer Helper reads Mail on the Mac (Full Disk Access) and sends through Mail.app after an
// approval card in the chat. `GET/PUT /api/device-connectors/apple-mail` carries the switch,
// the permission status and the accounts agents may use. The Mac edits it; the iPhone and iPad
// read the same route through the tunnel and show it read-only.

/// One account of Mail on the Mac.
public struct AppleMailAccount: Decodable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let address: String?
    public let allowed: Bool

    public init(id: String, name: String, address: String? = nil, allowed: Bool = true) {
        self.id = id
        self.name = name
        self.address = address
        self.allowed = allowed
    }

    /// "Gmail · me@example.com", or the one that is known.
    public var label: String {
        guard let address, !address.isEmpty, address != name else { return name }
        return "\(name) · \(address)"
    }
}

/// What the daemon says about the connector.
public struct AppleMailState: Decodable, Equatable, Sendable {
    public let enabled: Bool
    /// `ok`, `full_disk_access`, `no_mail` or `helper_unavailable`.
    public let status: String
    public let allAccounts: Bool
    public let allowedAccounts: [String]
    public let accounts: [AppleMailAccount]

    enum CodingKeys: String, CodingKey {
        case enabled, status, accounts
        case allAccounts = "all_accounts"
        case allowedAccounts = "allowed_accounts"
    }

    public init(enabled: Bool, status: String, allAccounts: Bool = true, allowedAccounts: [String] = [], accounts: [AppleMailAccount] = []) {
        self.enabled = enabled
        self.status = status
        self.allAccounts = allAccounts
        self.allowedAccounts = allowedAccounts
        self.accounts = accounts
    }

    public var readable: Bool { status == "ok" }
    public var needsFullDiskAccess: Bool { status == "full_disk_access" }

    /// The row's state in Settings > Connectors. On the iPhone nothing is an action: the
    /// connector is set up on the Mac.
    public func displayStatus(onMac: Bool) -> ConnectorDisplayStatus {
        if !enabled { return onMac ? .connect : .off }
        switch status {
        case "ok": return .connected
        case "full_disk_access": return onMac ? .setUp : .notAllowed
        case "no_mail": return .unavailable("Apple Mail is not set up on the Mac.")
        default: return .unavailable("Fondation Computer Helper is not responding on the Mac.")
        }
    }

    /// One line under the status: what agents may use.
    public var accountsSummary: String {
        if accounts.isEmpty { return readable ? "No account in Mail" : "Accounts show once Mail is readable" }
        let n = allAccounts ? accounts.count : accounts.filter(\.allowed).count
        let what = n == 1 ? "1 account" : "\(n) accounts"
        return allAccounts ? "All accounts (\(what))" : "\(what) of \(accounts.count)"
    }

    /// The permission line of the detail page.
    public var permissionLine: String {
        switch status {
        case "ok": "Full Disk Access is on for Fondation Computer Helper."
        case "full_disk_access": "Fondation Computer Helper needs Full Disk Access to read Mail."
        case "no_mail": "Apple Mail has no account on this Mac."
        default: "Fondation Computer Helper is not responding."
        }
    }
}

/// The Mac app's and the iPhone app's view of the connector.
@Observable
@MainActor
public final class AppleMailConnector {
    public static let shared = AppleMailConnector()

    public private(set) var state: AppleMailState?
    public private(set) var loading = false
    public var lastError: String?
    private var baseURL: URL?

    public init() {}

    public nonisolated static let path = "api/device-connectors/apple-mail"

    /// What agents read and can do, for the detail page.
    public nonisolated static let agentReads = [
        "Accounts, mailboxes and unread counts",
        "Sender, recipients, date, subject and text of the messages agents search or open",
        "Attachment names, not their content",
        "Sending always asks you on an approval card in the chat (Allow or Not now)",
    ]

    public nonisolated static let tools = ["mail_accounts", "mail_search", "mail_read", "mail_send"]

    public func start(baseURL: URL) {
        self.baseURL = baseURL
    }

    public func displayStatus(onMac: Bool) -> ConnectorDisplayStatus {
        state?.displayStatus(onMac: onMac) ?? (onMac ? .connect : .off)
    }

    @discardableResult
    public func refresh() async -> AppleMailState? {
        loading = true
        defer { loading = false }
        let (code, data) = await send("GET", body: nil)
        return apply(code, data)
    }

    public func setEnabled(_ on: Bool) async {
        let (code, data) = await send("PUT", body: ["enabled": on])
        apply(code, data)
    }

    /// All accounts (`ids` nil) or only `ids`.
    public func setAccounts(_ ids: [String]?) async {
        let body: [String: Any] = ids.map { ["accounts": $0] } ?? ["all_accounts": true]
        let (code, data) = await send("PUT", body: body)
        apply(code, data)
    }

    /// Turns one account on or off, starting from "all" when the list was open.
    public func toggle(account id: String, on: Bool) async {
        guard let state else { return }
        var ids = state.allAccounts ? state.accounts.map(\.id) : state.allowedAccounts
        if on, !ids.contains(id) { ids.append(id) }
        if !on { ids.removeAll { $0 == id } }
        let everyone = Set(state.accounts.map(\.id))
        await setAccounts(Set(ids) == everyone ? nil : ids)
    }

    @discardableResult
    private func apply(_ code: Int, _ data: Data) -> AppleMailState? {
        guard code == 200, let s = try? JSONDecoder().decode(AppleMailState.self, from: data) else {
            lastError = code == 404 ? "This Mac's Fondation is too old for Apple Mail. Update it." : "The Mac did not answer."
            return nil
        }
        lastError = nil
        state = s
        return s
    }

    private func send(_ method: String, body: [String: Any]?) async -> (Int, Data) {
        guard let baseURL else { return (0, Data()) }
        var req = URLRequest(url: baseURL.appendingPathComponent(Self.path))
        req.httpMethod = method
        req.timeoutInterval = 15
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, resp) = try await DaemonClient.shared.data(for: req)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch {
            return (0, Data())
        }
    }
}
