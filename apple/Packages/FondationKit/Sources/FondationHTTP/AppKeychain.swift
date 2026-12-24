import Foundation
import Security

/// The Keychain services where the app keeps passwords, by the names of the installed app. A new password goes in one of
/// them, or in a new case (`AppKeychainTests` reads the sources and fails for a Keychain call made elsewhere).
public enum AppKeychain: String, CaseIterable, Sendable {
    /// The voice key, the tokens of source control, and the token of each paired daemon.
    case vault = "com.ultra.fondation.vault"
    /// The keys of cloud dictation.
    case speech = "com.ultra.fondation.speech"

    /// The daemon and the installed app have the plain name; every other build of the Mac app has its own (`MacAppBuild`).
    public func service(bundleId: String?) -> String {
        MacAppBuild.mark(bundleId).map { rawValue + "." + $0 } ?? rawValue
    }

    /// Who can read a new password. Nil is the default of the system: the vault always had that one.
    var accessible: String? {
        switch self {
        case .vault: nil
        case .speech: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        }
    }
}

/// Where the passwords are: the Keychain in the apps, memory in the tests.
public protocol PasswordStore: Sendable {
    func read(service: String, account: String) -> Data?
    /// Replaces the password, or adds it.
    func write(_ data: Data, service: String, account: String, accessible: String?) -> Bool
    func delete(service: String, account: String)
}

/// The passwords of one build of the app.
public struct AppPasswords: Sendable {
    let store: any PasswordStore
    let bundleId: String?

    public init(store: any PasswordStore, bundleId: String?) {
        self.store = store
        self.bundleId = bundleId
    }

    /// The passwords of the running app. `swift test` is not an app: it keeps them in memory.
    public static let app = AppPasswords(store: usesKeychain(bundleId: Bundle.main.bundleIdentifier, path: Bundle.main.bundlePath)
        ? SystemPasswordStore() : MemoryPasswordStore(), bundleId: Bundle.main.bundleIdentifier)

    static func usesKeychain(bundleId: String?, path: String) -> Bool {
        #if os(macOS)
        bundleId == MacAppBuild.installed || path.hasSuffix(".app")
        #else
        true
        #endif
    }

    public func text(_ keychain: AppKeychain, _ account: String) -> String? {
        store.read(service: keychain.service(bundleId: bundleId), account: account).flatMap { String(data: $0, encoding: .utf8) }
    }

    @discardableResult
    public func save(_ text: String, _ keychain: AppKeychain, _ account: String) -> Bool {
        store.write(Data(text.utf8), service: keychain.service(bundleId: bundleId), account: account, accessible: keychain.accessible)
    }

    public func delete(_ keychain: AppKeychain, _ account: String) {
        store.delete(service: keychain.service(bundleId: bundleId), account: account)
    }
}

/// Generic passwords of the Keychain.
struct SystemPasswordStore: PasswordStore {
    static func query(service: String, account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    func read(service: String, account: String) -> Data? {
        var query = Self.query(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    func write(_ data: Data, service: String, account: String, accessible: String?) -> Bool {
        delete(service: service, account: account)
        var add = Self.query(service: service, account: account)
        add[kSecValueData as String] = data
        if let accessible { add[kSecAttrAccessible as String] = accessible }
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    func delete(service: String, account: String) {
        SecItemDelete(Self.query(service: service, account: account) as CFDictionary)
    }
}

/// Passwords that end with the process.
public final class MemoryPasswordStore: PasswordStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    public init() {}

    /// `service account` of each password.
    public var names: [String] { lock.withLock { values.keys.sorted() } }

    public func read(service: String, account: String) -> Data? { lock.withLock { values[service + " " + account] } }
    public func write(_ data: Data, service: String, account: String, accessible: String?) -> Bool {
        lock.withLock { values[service + " " + account] = data }
        return true
    }
    public func delete(service: String, account: String) { lock.withLock { _ = values.removeValue(forKey: service + " " + account) } }
}
