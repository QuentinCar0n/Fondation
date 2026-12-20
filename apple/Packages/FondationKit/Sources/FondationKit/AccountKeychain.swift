import CryptoKit
import Foundation
import os
import Security

/// Where the account secrets (device keys, session) are read and written. The apps use the
/// keychain (`AccountKeychain.system`); tests pass a fake, so they never touch a real item.
/// A read tells "absent" (`notFound`, the only state that means signed out) from a failure.
public protocol AccountSecretStore: Sendable {
    func load(service: String, account: String, allowOneTimePrompt: Bool) -> AccountKeychain.Lookup
    @discardableResult func write(_ data: Data, service: String, account: String) -> Bool
    func delete(service: String, account: String)
    /// True when the secrets of this slot live in process memory only (ad-hoc builds): the
    /// account does not survive a quit.
    func isEphemeral(account: String) -> Bool
}

/// Keychain storage of the Fondation account secrets (device keys, session): generic passwords,
/// this device only, never synced.
///
/// macOS: the items live in the data protection keychain (the iOS-style keychain, access by
/// entitlement). The legacy file-based login keychain ties each item to the code signature of
/// the binary that created it, so every rebuild signed differently (ad-hoc Debug builds, another
/// certificate) made macOS ask for the login keychain password. Items an older version left in
/// the login keychain move once, without any dialog, then the legacy copy is deleted.
///
/// Where each item lives, by build:
/// - App signed with its application identifier (Xcode builds, release with a provisioning
///   profile): data protection keychain, default access group of the app.
/// - Signed by a team without a profile (Developer ID release without account capabilities):
///   legacy login keychain, read without UI; its signature stays the same across updates.
/// - Ad-hoc or unsigned (agents' local builds, `swift test`): never the user's items. With
///   FONDATION_ACCOUNT_KEYS_ACCOUNT set, the legacy keychain under that test slot, without UI;
///   otherwise process memory only (the identity lasts until the process quits).
public enum AccountKeychain {
    public enum Lookup: Equatable, Sendable {
        case found(Data)
        case notFound
        case failed(OSStatus)
        /// A legacy item exists, macOS needs the login password to release it, and the one
        /// allowed prompt is spent (denied now or earlier). The caller may start over.
        case abandoned

        public var data: Data? { if case .found(let d) = self { return d } else { return nil } }
    }

    public enum Backend: String, Sendable {
        case dataProtection, legacy, memory
    }

    /// Why macOS asked for (or would need) the login keychain password, for the account screen.
    nonisolated(unsafe) public static var notice: String?

    static let log = Logger(subsystem: "com.ultra.fondation", category: "keychain")
    static let defaultAccount = "default"
    /// Marks that the one-time login keychain prompt was used for an account (never shown twice).
    static let promptedService = "fondation.account.keychain-prompted"

    // MARK: Public API

    /// Read state without returning the data (tells "absent" from a real error).
    public static func status(service: String, account: String) -> OSStatus {
        switch load(service: service, account: account) {
        case .found: return errSecSuccess
        case .notFound: return errSecItemNotFound
        case .failed(let s): return s
        case .abandoned: return errSecInteractionNotAllowed
        }
    }

    /// The account slot of this process: "default", or a test slot from
    /// FONDATION_ACCOUNT_KEYS_ACCOUNT.
    public static var currentAccount: String {
        ProcessInfo.processInfo.environment["FONDATION_ACCOUNT_KEYS_ACCOUNT"] ?? defaultAccount
    }

    /// The real keychain, behind `AccountSecretStore`.
    public static let system: any AccountSecretStore = System()

    struct System: AccountSecretStore {
        func load(service: String, account: String, allowOneTimePrompt: Bool) -> Lookup {
            AccountKeychain.load(service: service, account: account, allowOneTimePrompt: allowOneTimePrompt)
        }
        func write(_ data: Data, service: String, account: String) -> Bool {
            AccountKeychain.write(data, service: service, account: account)
        }
        func delete(service: String, account: String) {
            AccountKeychain.delete(service: service, account: account)
        }
        func isEphemeral(account: String) -> Bool { AccountKeychain.backend(for: account) == .memory }
    }

    /// Loads an item. macOS: data protection keychain first; when it has nothing, the legacy
    /// login keychain is read without UI and the item moves to the data protection keychain.
    /// `allowOneTimePrompt`: when the legacy item cannot be read without the login password,
    /// explain why and let macOS ask once ever for this account (the device identity only:
    /// losing it unpairs this device from the account).
    public static func load(service: String, account: String, allowOneTimePrompt: Bool = false) -> Lookup {
        switch backend(for: account) {
        case .memory:
            return Memory.shared.get(service, account).map(Lookup.found) ?? .notFound
        case .dataProtection:
            let primary = dpRead(service, account)
            #if os(macOS)
            guard primary == .notFound else { return primary }
            return migrateFromLegacy(service: service, account: account, allowOneTimePrompt: allowOneTimePrompt)
            #else
            return primary
            #endif
        case .legacy:
            #if os(macOS)
            let found = Legacy.read(service, account)
            guard case .failed(let s) = found, Legacy.needsUI(s) else { return found }
            guard allowOneTimePrompt && isTeamSigned else { return found }
            switch promptOnce(service: service, account: account, backend: .legacy) {
            case .data(let d): return .found(d)
            case .spent: return .abandoned
            case .unavailable: return found
            }
            #else
            return .notFound
            #endif
        }
    }

    @discardableResult
    public static func write(_ data: Data, service: String, account: String) -> Bool {
        switch backend(for: account) {
        case .memory:
            Memory.shared.set(data, service, account)
            return true
        case .dataProtection:
            return dpWrite(data, service, account)
        case .legacy:
            #if os(macOS)
            return Legacy.write(data, service, account)
            #else
            return false
            #endif
        }
    }

    /// Deletes the item everywhere this build may have kept it (macOS: the legacy copy too).
    public static func delete(service: String, account: String) {
        switch backend(for: account) {
        case .memory:
            Memory.shared.remove(service, account)
        case .dataProtection:
            SecItemDelete(dpQuery(service, account) as CFDictionary)
            #if os(macOS)
            Legacy.delete(service, account)
            #endif
        case .legacy:
            #if os(macOS)
            Legacy.delete(service, account)
            #endif
        }
    }

    // MARK: Backend choice

    public static func backend(for account: String) -> Backend {
        #if os(macOS)
        chooseBackend(hasApplicationIdentifier: hasApplicationIdentifier, teamSigned: isTeamSigned,
                      testSlot: account != defaultAccount)
        #else
        .dataProtection
        #endif
    }

    /// Pure rule behind `backend(for:)` (macOS).
    static func chooseBackend(hasApplicationIdentifier: Bool, teamSigned: Bool, testSlot: Bool) -> Backend {
        if hasApplicationIdentifier { return .dataProtection }
        if teamSigned || testSlot { return .legacy }
        return .memory
    }

    #if os(macOS)
    /// The data protection keychain needs an application identifier (or keychain access groups)
    /// in the code signature: Xcode-signed builds and releases with a provisioning profile.
    static let hasApplicationIdentifier: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        for key in ["com.apple.application-identifier", "keychain-access-groups"] {
            if SecTaskCopyValueForEntitlement(task, key as CFString, nil) != nil { return true }
        }
        return false
    }()

    /// Signed by a team (Apple Development or Developer ID), not ad-hoc: the legacy keychain
    /// recognises the same signature after every rebuild.
    static let isTeamSigned: Bool = {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any], let team = dict[kSecCodeInfoTeamIdentifier as String] as? String
        else { return false }
        return !team.isEmpty
    }()
    #else
    static let isTeamSigned = true
    #endif

    // MARK: Data protection keychain

    static func dpQuery(_ service: String, _ account: String) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        #if os(macOS)
        q[kSecUseDataProtectionKeychain as String] = true
        #endif
        return q
    }

    static func dpRead(_ service: String, _ account: String) -> Lookup {
        var q = dpQuery(service, account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let s = SecItemCopyMatching(q as CFDictionary, &out)
        if s == errSecSuccess, let d = out as? Data { return .found(d) }
        if s == errSecItemNotFound { return .notFound }
        return .failed(s == errSecSuccess ? errSecDecode : s)
    }

    /// Adds the item, or updates it in place: the old value is never deleted before the new one
    /// is stored.
    static func dpWrite(_ data: Data, _ service: String, _ account: String) -> Bool {
        var add = dpQuery(service, account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrSynchronizable as String] = false
        let s = SecItemAdd(add as CFDictionary, nil)
        if s == errSecDuplicateItem {
            let attrs: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            let u = SecItemUpdate(dpQuery(service, account) as CFDictionary, attrs as CFDictionary)
            if u != errSecSuccess { log.error("keychain_update_failed service=\(service, privacy: .public) status=\(u)") }
            return u == errSecSuccess
        }
        if s != errSecSuccess { log.error("keychain_add_failed service=\(service, privacy: .public) status=\(s)") }
        return s == errSecSuccess
    }

    // MARK: Migration (macOS)

    #if os(macOS)
    static func migrateFromLegacy(service: String, account: String, allowOneTimePrompt: Bool) -> Lookup {
        var legacy = Legacy.read(service, account)
        if case .failed(let s) = legacy, Legacy.needsUI(s) {
            log.error("keychain_legacy_locked service=\(service, privacy: .public) status=\(s)")
            guard allowOneTimePrompt else { return legacy }
            switch promptOnce(service: service, account: account, backend: .dataProtection) {
            case .data(let d): legacy = .found(d)
            case .spent: return .abandoned
            case .unavailable: return legacy
            }
        }
        guard case .found(let data) = legacy else { return legacy }
        if dpWrite(data, service, account), dpRead(service, account) == .found(data) {
            Legacy.delete(service, account)
            log.info("keychain_migrated service=\(service, privacy: .public)")
        } else {
            // The legacy copy stays: the next launch tries the move again.
            log.error("keychain_migration_write_failed service=\(service, privacy: .public)")
        }
        return .found(data)
    }

    /// The legacy item needs the login keychain password. Explains why, then lets macOS ask:
    /// once ever per account, recorded before the dialog so a Deny or a crash never asks again.
    enum PromptResult { case data(Data), spent, unavailable }

    static func promptOnce(service: String, account: String, backend: Backend) -> PromptResult {
        let spentNotice = "The previous identity of this Mac stayed in the login keychain, which needs your password to release it. Fondation asked once and does not ask again: sign in to your account again."
        let marker: Lookup = backend == .dataProtection ? dpRead(promptedService, account) : Legacy.read(promptedService, account)
        switch markerState(marker) {
        case .spent:
            notice = spentNotice
            return .spent
        case .unreadable:
            return .unavailable
        case .unused:
            break
        }
        let flag = Data("1".utf8)
        let saved = backend == .dataProtection ? dpWrite(flag, promptedService, account) : Legacy.write(flag, promptedService, account)
        guard saved else { return .unavailable }
        log.notice("keychain_legacy_prompt service=\(service, privacy: .public)")
        explainPrompt()
        if case .found(let d) = Legacy.read(service, account, allowUI: true) {
            notice = "Fondation moved this Mac's account identity out of the login keychain. macOS asked for your password this one time."
            return .data(d)
        }
        notice = spentNotice
        return .spent
    }

    enum MarkerState: Equatable { case unused, spent, unreadable }

    /// What the one-time prompt marker says. A marker this build cannot read because its
    /// access list names another signature (a build signed differently left it) still proves
    /// the prompt was used: it counts as spent, so the account offers Start over instead of a
    /// "try again" that can never succeed (errSecAuthFailed after a reinstall).
    static func markerState(_ marker: Lookup) -> MarkerState {
        switch marker {
        case .found, .abandoned: return .spent
        case .notFound: return .unused
        case .failed(let s): return Legacy.needsUI(s) ? .spent : .unreadable
        }
    }

    static func explainPrompt() {
        var response: CFOptionFlags = 0
        CFUserNotificationDisplayAlert(
            0, kCFUserNotificationNoteAlertLevel, nil, nil, nil,
            "Fondation needs your login password one time" as CFString,
            ("This Mac's Fondation identity was saved by an older version in the login keychain. "
             + "Fondation is moving it to a safer place that never asks again. macOS will now ask "
             + "for your login keychain password: choose Allow. If you deny, sign in to your "
             + "Fondation account again on this Mac.") as CFString,
            "Continue" as CFString, nil, nil, &response)
    }

    /// The legacy file-based keychain, always without UI unless a call says otherwise.
    ///
    /// Each item's access list names the signature of the build that created it. A build
    /// signed differently (Apple Development, then Developer ID) cannot read it (errSecAuthFailed),
    /// cannot delete it (errSecInvalidOwnerEdit), and an update from it succeeds but leaves the
    /// item unreadable for every build. So a foreign item is never written over: this build
    /// writes its own slot instead, the account name tagged with a hash of its designated
    /// requirement, and reads that slot first. Developer ID requirements stay the same across
    /// updates, so a released app keeps reading the plain slot it wrote.
    enum Legacy {
        enum Slot: Equatable { case plain, own, none }
        typealias SetFn = @convention(c) (DarwinBoolean) -> OSStatus
        typealias GetFn = @convention(c) (UnsafeMutablePointer<DarwinBoolean>) -> OSStatus

        // SecKeychainSetUserInteractionAllowed is the only switch the legacy keychain honours
        // (kSecUseAuthenticationUI applies to the data protection keychain only). It is
        // deprecated, so it is looked up at run time; when missing, no legacy secret is read.
        static let setUI: SetFn? = symbol("SecKeychainSetUserInteractionAllowed")
        static let getUI: GetFn? = symbol("SecKeychainGetUserInteractionAllowed")
        static let lock = NSLock()

        static func symbol<T>(_ name: String) -> T? {
            guard let h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW),
                  let p = dlsym(h, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }

        static func needsUI(_ s: OSStatus) -> Bool {
            s == errSecInteractionNotAllowed || s == errSecAuthFailed || s == errSecUserCanceled
        }

        static func query(_ service: String, _ account: String) -> [String: Any] {
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
             kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: false]
        }

        /// Runs `body` with keychain UI off for this process, then restores the previous state.
        static func withoutUI<T>(_ body: () -> T) -> T? {
            guard let setUI, let getUI else { return nil }
            lock.lock(); defer { lock.unlock() }
            var previous: DarwinBoolean = true
            _ = getUI(&previous)
            _ = setUI(false)
            defer { _ = setUI(previous) }
            return body()
        }

        /// Short hash of this build's designated requirement: the tag of its own slot.
        static let ownTag: String? = {
            var code: SecCode?
            var staticCode: SecStaticCode?
            var req: SecRequirement?
            var text: CFString?
            guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
                  SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
                  SecCodeCopyDesignatedRequirement(staticCode, [], &req) == errSecSuccess, let req,
                  SecRequirementCopyString(req, [], &text) == errSecSuccess, let text
            else { return nil }
            return AccountCerts.hex(SHA256.hash(data: Data((text as String).utf8)).prefix(6))
        }()

        static func ownAccount(_ account: String) -> String? { ownTag.map { "\(account)#\($0)" } }

        /// Where a write goes. `ownExists`: this build already has its own slot. `plain`: what
        /// reading the plain slot without UI gave. A plain item another signature owns is
        /// never updated (that would destroy it); without an own slot the write is refused.
        static func writeSlot(ownExists: Bool, ownAvailable: Bool, plain: Lookup) -> Slot {
            if ownExists { return .own }
            if case .failed(let s) = plain, needsUI(s) { return ownAvailable ? .own : .none }
            return .plain
        }

        static func exists(_ service: String, _ account: String) -> Bool {
            var q = query(service, account)
            q[kSecReturnAttributes as String] = true
            return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
        }

        /// Own slot first (always this build's), then the plain slot.
        static func read(_ service: String, _ account: String, allowUI: Bool = false) -> Lookup {
            if let own = ownAccount(account) {
                let mine = readSlot(service, own, allowUI: false)
                if mine != .notFound { return mine }
            }
            return readSlot(service, account, allowUI: allowUI)
        }

        static func readSlot(_ service: String, _ account: String, allowUI: Bool) -> Lookup {
            var q = query(service, account)
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            let run = { () -> Lookup in
                var out: CFTypeRef?
                let s = SecItemCopyMatching(q as CFDictionary, &out)
                if s == errSecSuccess, let d = out as? Data { return .found(d) }
                if s == errSecItemNotFound { return .notFound }
                return .failed(s == errSecSuccess ? errSecDecode : s)
            }
            if allowUI { return run() }
            if let r = withoutUI(run) { return r }
            // No way to forbid the dialog: report a present item as locked, never read it.
            return exists(service, account) ? .failed(errSecInteractionNotAllowed) : .notFound
        }

        /// Writes, then reads back: true only when this build can read what it stored.
        static func write(_ data: Data, _ service: String, _ account: String) -> Bool {
            let own = ownAccount(account)
            let slot = writeSlot(ownExists: own.map { exists(service, $0) } ?? false, ownAvailable: own != nil,
                                 plain: readSlot(service, account, allowUI: false))
            let target: String
            switch slot {
            case .plain: target = account
            case .own: target = own ?? account
            case .none:
                log.error("keychain_legacy_foreign_item service=\(service, privacy: .public)")
                return false
            }
            if slot == .own { log.notice("keychain_legacy_own_slot service=\(service, privacy: .public)") }
            guard store(data, service, target) else { return false }
            return readSlot(service, target, allowUI: false) == .found(data)
        }

        static func store(_ data: Data, _ service: String, _ account: String) -> Bool {
            let r = withoutUI { () -> OSStatus in
                var add = query(service, account)
                add[kSecValueData as String] = data
                add[kSecAttrSynchronizable as String] = false
                let s = SecItemAdd(add as CFDictionary, nil)
                guard s == errSecDuplicateItem else { return s }
                return SecItemUpdate(query(service, account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            }
            return r == errSecSuccess
        }

        /// Both slots. A plain item another signature owns stays (macOS refuses the delete).
        static func delete(_ service: String, _ account: String) {
            if let own = ownAccount(account) { _ = withoutUI { SecItemDelete(query(service, own) as CFDictionary) } }
            _ = withoutUI { SecItemDelete(query(service, account) as CFDictionary) }
        }
    }
    #endif

    // MARK: Self-test (Debug builds)

    /// FONDATION_KEYCHAIN_SELFTEST=seed-legacy|check|cleanup with FONDATION_ACCOUNT_KEYS_ACCOUNT
    /// set to a test slot: proves the move out of the login keychain on a real signed build,
    /// never on the user's own items ("default"). Prints one line per fact, then exits.
    public static func runSelfTestIfRequested() {
        #if DEBUG && os(macOS)
        let env = ProcessInfo.processInfo.environment
        guard let mode = env["FONDATION_KEYCHAIN_SELFTEST"], let account = env["FONDATION_ACCOUNT_KEYS_ACCOUNT"],
              account != defaultAccount else { return }
        let keysService = "fondation.account.device-keys", sessionService = "fondation.account.session"
        func out(_ s: String) { FileHandle.standardOutput.write(Data((s + "\n").utf8)) }
        out("backend=\(backend(for: account).rawValue) app_identifier=\(hasApplicationIdentifier) team_signed=\(isTeamSigned)")
        switch mode {
        case "seed-legacy":
            var raw = Data(count: 64)
            _ = raw.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 64, $0.baseAddress!) }
            let keys = Legacy.write(raw, keysService, account)
            let session = Legacy.write(Data("{\"selftest\":true}".utf8), sessionService, account)
            let id = (try? Curve25519.Signing.PrivateKey(rawRepresentation: raw.suffix(32))).map { AccountCerts.deviceID(signPub: $0.publicKey.rawRepresentation) } ?? "invalid"
            out("seeded_legacy keys=\(keys) session=\(session) device_id=\(id)")
        case "check":
            out("legacy_before keys=\(Legacy.exists(keysService, account)) session=\(Legacy.exists(sessionService, account))")
            func describe(_ r: AccountDeviceKeys.Load) -> String {
                switch r {
                case .ready(let k): return "device_id=\(k.deviceID)"
                case .unavailable(let why): return "unavailable=\(why.title)"
                }
            }
            let first = AccountDeviceKeys.load(account: account)
            out("load \(describe(first)) notice=\(notice ?? "none")")
            let session: String
            switch load(service: sessionService, account: account) {
            case .found(let d): session = String(decoding: d, as: UTF8.self)
            case .notFound: session = "none"
            case .failed(let s): session = "failed(\(s))"
            case .abandoned: session = "abandoned"
            }
            out("session=\(session)")
            out("legacy_after keys=\(Legacy.exists(keysService, account)) session=\(Legacy.exists(sessionService, account))")
            out("dp keys=\(dpRead(keysService, account).data != nil) session=\(dpRead(sessionService, account).data != nil)")
            if case .ready(let a) = first, case .ready(let b) = AccountDeviceKeys.load(account: account) {
                out("reload same_identity=\(a.deviceID == b.deviceID)")
            } else {
                out("reload same_identity=unknown")
            }
        case "cleanup":
            for svc in [keysService, sessionService, promptedService] {
                SecItemDelete(dpQuery(svc, account) as CFDictionary)
                Legacy.delete(svc, account)
            }
            out("cleaned legacy=\(Legacy.exists(keysService, account)) dp=\(dpRead(keysService, account).data != nil)")
        default:
            out("unknown mode \(mode)")
        }
        exit(0)
        #endif
    }

    // MARK: Memory

    final class Memory: @unchecked Sendable {
        static let shared = Memory()
        private let lock = NSLock()
        private var items: [String: Data] = [:]
        private func key(_ s: String, _ a: String) -> String { s + "\u{0}" + a }
        func get(_ s: String, _ a: String) -> Data? { lock.lock(); defer { lock.unlock() }; return items[key(s, a)] }
        func set(_ d: Data, _ s: String, _ a: String) { lock.lock(); items[key(s, a)] = d; lock.unlock() }
        func remove(_ s: String, _ a: String) { lock.lock(); items[key(s, a)] = nil; lock.unlock() }
    }
}
