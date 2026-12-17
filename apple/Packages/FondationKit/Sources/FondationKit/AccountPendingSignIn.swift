import Foundation

/// A sign-in this app started itself (GitHub web sheet, email magic link, GitHub link), kept in
/// `UserDefaults` so it survives the app being killed while the user is in Mail or Safari.
/// `AccountStore.handle(url:)` only acts on a `fondation://auth/...` URL that matches one.
///
/// The account service does not carry a client `state` through its redirects to
/// `fondation://auth/...` (GitHub's `state` is server-side only), so the nonce stays local:
/// it tells two attempts apart, it is not checked against the URL.
public struct AccountPendingSignIn: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case github, githubLink, email
    }

    public let kind: Kind
    public let createdAt: Date
    public let nonce: String

    public init(kind: Kind, createdAt: Date = Date(), nonce: String = AccountPendingSignIn.randomNonce()) {
        self.kind = kind
        self.createdAt = createdAt
        self.nonce = nonce
    }

    /// The magic link mail can sit for a while; the GitHub sheet is a few clicks.
    public var lifetime: TimeInterval {
        switch kind {
        case .email: return 30 * 60
        case .github, .githubLink: return 10 * 60
        }
    }

    public func isExpired(now: Date = Date()) -> Bool {
        now < createdAt.addingTimeInterval(-60) || now >= createdAt.addingTimeInterval(lifetime)
    }

    public static func randomNonce() -> String {
        var g = SystemRandomNumberGenerator()
        return (0..<4).map { _ in String(format: "%016llx", g.next() as UInt64) }.joined()
    }

    static let defaultsKey = "fondation.account.pendingSignIn"

    public static func begin(_ kind: Kind, defaults: UserDefaults = .standard) {
        save(AccountPendingSignIn(kind: kind), defaults: defaults)
    }

    public static func save(_ p: AccountPendingSignIn, defaults: UserDefaults = .standard) {
        if let d = try? JSONEncoder().encode(p) { defaults.set(d, forKey: defaultsKey) }
    }

    /// The pending sign-in, if any and not expired (an expired one is removed).
    public static func current(now: Date = Date(), defaults: UserDefaults = .standard) -> AccountPendingSignIn? {
        guard let d = defaults.data(forKey: defaultsKey),
              let p = try? JSONDecoder().decode(AccountPendingSignIn.self, from: d) else { return nil }
        if p.isExpired(now: now) { clear(defaults: defaults); return nil }
        return p
    }

    public static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: defaultsKey)
    }
}
