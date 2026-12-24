import Foundation
import FondationWidgetCore
import Observation

// Use a saved password after an approval instead of typing it (#2). Contract:
// docs/specs/2026-12-23-secret-approval.md. The daemon sends names only (source, item, vault,
// requester, site); a value never reaches the app, so there is none to keep or to log here.
//
// - `SecretApprovalDetail`: the text of a card, split into its lines and the agent's reason;
// - `SecretApprovals`: what each open card offers, and the uses that are always allowed.

public extension TurnItem {
    /// An `approval_request` or a question about a saved password.
    var isSecretApproval: Bool { SecretApprovalID.matches(kind.requestId) }

    /// The whole title of a saved password card, nil for any other item.
    var secretApprovalTitle: String? {
        guard isSecretApproval, let t = kind.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    /// `"Supabase (Soma)" for app.supabase.com`: the item and its destination, for one-line places.
    var secretApprovalShortTitle: String? { secretApprovalTitle.map(SecretApprovalWords.short) }
}

/// The lines under the title of a saved password card.
public struct SecretApprovalDetail: Equatable, Sendable {
    public struct Line: Equatable, Sendable {
        public let label: String
        public let value: String
    }

    static let reasonLabel = "Reason it gave"

    public let lines: [Line]
    /// Written by the agent: shown as a quote, never as Fondation's word.
    public let reason: String?

    /// Where the password goes, when the title does not name it.
    var site: [Line] { lines.filter { $0.label == "Site" } }
    var others: [Line] { lines.filter { $0.label != "Site" } }

    /// `Values: ...`, `Vault: ...`, one per line. The reason comes last and keeps every line after
    /// it, so an agent cannot add a line of its own ("Vault: ...") to the card.
    public init(_ text: String?) {
        var lines: [Line] = []
        var reason: [String] = []
        for raw in (text ?? "").split(whereSeparator: \.isNewline).map(String.init) {
            if !reason.isEmpty { reason.append(raw); continue }
            let parts = raw.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[1].isEmpty else {
                if !raw.trimmingCharacters(in: .whitespaces).isEmpty { lines.append(Line(label: "", value: raw)) }
                continue
            }
            if parts[0] == Self.reasonLabel { reason.append(parts[1]) } else { lines.append(Line(label: parts[0], value: parts[1])) }
        }
        self.lines = lines
        self.reason = reason.isEmpty ? nil : reason.joined(separator: " ")
    }
}

/// Fixed words of the saved password cards.
public enum SecretApprovalWords {
    static let notConfirmed = "Not confirmed. Nothing was sent."
    /// Read by the system after "Fondation is trying to" on the Mac.
    static let ownerReason = "always allow the use of this saved password"
    /// The request in a few words, where the card itself does not fit.
    static func headline(_ requestId: String?) -> String {
        SecretApprovalID.isUnlock(requestId) ? "Unlock a password manager" : "Use a saved password"
    }

    /// `OnePass: Fondation would like to use "X" for Y` reads `"X" for Y`. Any other title stays whole.
    static func short(_ title: String) -> String {
        guard let r = title.range(of: "Fondation would like to use ") else { return title }
        let rest = String(title[r.upperBound...])
        return rest.isEmpty ? title : rest
    }

    /// Who "Always allow" covers, in plain words. The daemon binds it to the requester's key: a
    /// project, the chat itself when it has none, or one bot or automation.
    static func alwaysCovers(_ card: PendingSecretApproval) -> String {
        "Always allow covers \(who(card)), on every page of this site."
    }

    /// The same, next to "Always allow" in the menu: nobody chooses it without its scope in view.
    static func alwaysScope(_ card: PendingSecretApproval) -> String {
        "\(capital(who(card))), the whole site"
    }

    /// The same, once chosen, in the list "Always allowed": the site is named there.
    static func alwaysLine(_ requester: PendingSecretApproval.Requester, site: String) -> String {
        [capital(who(requester)), site].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private static func capital(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }

    private static func who(_ card: PendingSecretApproval) -> String { who(card.requester) }

    private static func who(_ requester: PendingSecretApproval.Requester) -> String {
        let title = requester.title
        let anAgent = "an agent in "
        return requester.isShared && title.hasPrefix(anAgent) ? "every agent in " + title.dropFirst(anAgent.count) : title
    }
}

/// An open card of `GET /api/device-connectors/secret-approvals`.
public struct PendingSecretApproval: Decodable, Equatable, Sendable {
    public struct Requester: Decodable, Equatable, Sendable {
        public let key: String
        public let title: String
        /// More than one agent answers to this key: a project, or a chat without one.
        var isShared: Bool { key.hasPrefix("project:") || key.hasPrefix("thread:") }
    }

    public let requestId: String
    /// `approve`, `unlock` for a locked password manager, or `choose` for the question that asks
    /// which item.
    public let kind: String
    public let requester: Requester
    /// `page` or `process`.
    public let destination: String
    public let choices: [ApprovalScope]

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id", kind, requester, destination, choices
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestId = try c.decode(String.self, forKey: .requestId)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "approve"
        requester = try c.decode(Requester.self, forKey: .requester)
        destination = try c.decodeIfPresent(String.self, forKey: .destination) ?? "page"
        // An answer this app does not know is left out, never guessed. Nobody can say which command
        // reads the value: an older daemon that offers more than once for one is not followed.
        let offered = (try c.decodeIfPresent([String].self, forKey: .choices) ?? []).compactMap(ApprovalScope.init(mode:))
        choices = destination == "page" ? offered : offered.filter { $0 != .session && $0 != .always }
    }
}

/// A use the owner always allows.
public struct AlwaysSecretApproval: Decodable, Equatable, Identifiable, Sendable {
    public let id: String
    public let item: String
    public let requester: PendingSecretApproval.Requester
    /// `page:<site>`: every page of that site. Anything else has a title only.
    public let destination: String
    public let destinationTitle: String

    /// "Every agent in Soma, all of supabase.com": what is allowed, not only where it was first asked.
    public var line: String {
        let page = "page:"
        let site = destination.hasPrefix(page) && destination.count > page.count ? "all of " + destination.dropFirst(page.count) : destinationTitle
        return SecretApprovalWords.alwaysLine(requester, site: site)
    }

    enum CodingKeys: String, CodingKey {
        case id, item, requester, destination, requesterTitle = "requester_title", destinationTitle = "destination_title"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        item = try c.decodeIfPresent(String.self, forKey: .item) ?? "Saved password"
        requester = .init(key: try c.decodeIfPresent(String.self, forKey: .requester) ?? "",
                          title: try c.decodeIfPresent(String.self, forKey: .requesterTitle) ?? "")
        destination = try c.decodeIfPresent(String.self, forKey: .destination) ?? ""
        destinationTitle = try c.decodeIfPresent(String.self, forKey: .destinationTitle) ?? ""
    }
}

public struct SecretApprovalList: Decodable, Equatable, Sendable {
    public let pending: [PendingSecretApproval]
    public let always: [AlwaysSecretApproval]

    enum CodingKeys: String, CodingKey { case pending, always }

    /// One entry that does not decode is left out; the others stay.
    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pending = (try c.decodeIfPresent([Lossy<PendingSecretApproval>].self, forKey: .pending) ?? []).compactMap(\.value)
        always = (try c.decodeIfPresent([Lossy<AlwaysSecretApproval>].self, forKey: .always) ?? []).compactMap(\.value)
    }
}

@Observable
@MainActor
public final class SecretApprovals {
    public static let shared = SecretApprovals()

    /// What each card seen so far offers, by request id.
    public private(set) var cards: [String: PendingSecretApproval] = [:]
    /// Uses that are always allowed. Empty with a daemon that does not have them.
    public private(set) var always: [AlwaysSecretApproval] = []
    public private(set) var error: String?

    /// Touch ID, Face ID or the device password, before a lasting grant.
    @ObservationIgnored var confirmOwner: @MainActor (String) async -> Bool = { await OwnerAuthentication.confirm(reason: $0) }
    /// Sends the answer of a card, a lasting one only after the owner confirmed. False: the owner did
    /// not confirm and nothing was sent.
    func sendConfirmed(_ answer: ApprovalAnswer, _ send: (ApprovalAnswer) -> Void) async -> Bool {
        if answer.scope == .always {
            guard await confirmOwner(SecretApprovalWords.ownerReason) else { return false }
        }
        send(answer)
        return true
    }

    /// Test seam: replaces the daemon.
    @ObservationIgnored var send: (URLRequest) async throws -> (Data, URLResponse) = { try await DaemonClient.shared.data(for: $0) }

    init() {}

    private static let path = "api/device-connectors/secret-approvals"

    func apply(_ list: SecretApprovalList) {
        for card in list.pending { cards[card.requestId] = card }
        always = list.always
    }

    /// False when the daemon did not answer, or does not have the route.
    @discardableResult
    public func refresh(_ base: URL) async -> Bool {
        let (code, data) = await call("GET", base.appendingPathComponent(Self.path))
        guard code == 200, let list = try? JSONDecoder().decode(SecretApprovalList.self, from: data) else {
            if code == 404 { always = [] }
            return false
        }
        apply(list)
        return true
    }

    /// Reads what a card offers. Until it is known, the card offers once and a refusal.
    func load(_ requestId: String, _ base: URL) async {
        for wait in [0, 1, 3, 8] where cards[requestId] == nil {
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            if Task.isCancelled { return }
            await refresh(base)
        }
    }

    public func revoke(_ grant: AlwaysSecretApproval, _ base: URL) async {
        // 404: already gone, for example removed on another device.
        await remove(base.appendingPathComponent(Self.path).appendingPathComponent(grant.id), base) { $0 == 404 }
    }

    public func revokeAll(_ base: URL) async {
        await remove(base.appendingPathComponent(Self.path), base) { _ in false }
    }

    private func remove(_ url: URL, _ base: URL, alsoDone: (Int) -> Bool) async {
        let (code, _) = await call("DELETE", url)
        let done = (200..<300).contains(code) || alsoDone(code)
        await refresh(base)
        error = done ? nil : "Could not remove it. Try again."
    }

    private func call(_ method: String, _ url: URL) async -> (Int, Data) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 15
        guard let (data, resp) = try? await send(req) else { return (0, Data()) }
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}
