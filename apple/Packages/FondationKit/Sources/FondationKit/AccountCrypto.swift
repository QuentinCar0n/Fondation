import CryptoKit
import Foundation
import Security

// Fondation Connect keys and signed statements. Byte layout shared with the account service
// (services/account/internal/certs) and the daemon (crates/fondation-remote/src/cloud_certs.rs).

public enum AccountB64 {
    public static func encode(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }
}

public enum AccountCerts {
    static func hex(_ d: some Sequence<UInt8>) -> String { d.map { String(format: "%02x", $0) }.joined() }

    public static func sha256(_ d: Data) -> Data { Data(SHA256.hash(data: d)) }

    public static func deviceID(signPub: Data) -> String { "dev_" + hex(sha256(signPub).prefix(12)) }
    public static func hostID(signPub: Data) -> String { "host_" + hex(sha256(signPub).prefix(12)) }
    public static func rootFingerprint(_ rootSignPub: Data) -> String { hex(sha256(rootSignPub).prefix(8)) }

    public static func deviceCert(id: String, noise: Data, sign: Data, issuer: String) -> Data {
        Data("fondation-device-cert/1\ndevice:\(id)\nnoise:\(AccountB64.encode(noise))\nsign:\(AccountB64.encode(sign))\nissuer:\(issuer)".utf8)
    }

    public static func hostCert(id: String, noise: Data, sign: Data, issuer: String) -> Data {
        Data("fondation-host-cert/1\nhost:\(id)\nnoise:\(AccountB64.encode(noise))\nsign:\(AccountB64.encode(sign))\nissuer:\(issuer)".utf8)
    }

    public static func revocation(target: String, issuer: String, at: Int64) -> Data {
        Data("fondation-revoke/1\ntarget:\(target)\nissuer:\(issuer)\nat:\(at)".utf8)
    }

    public static func proofOfPossession(purpose: String, id: String, nonce: Data) -> Data {
        Data("fondation-pop/1\n\(purpose)\n\(id)\n\(AccountB64.encode(nonce))".utf8)
    }

    /// Format: first 40 bits of a SHA-256, Crockford base32, "XXXX-XXXX".
    public static func approvalCode(signPub: Data, noisePub: Data) -> String {
        var h = SHA256()
        h.update(data: Data("fondation-code/1".utf8))
        h.update(data: signPub)
        h.update(data: noisePub)
        let s = Array(h.finalize())
        let v = (UInt64(s[0]) << 32) | (UInt64(s[1]) << 24) | (UInt64(s[2]) << 16) | (UInt64(s[3]) << 8) | UInt64(s[4])
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        var out = ""
        for i in stride(from: 7, through: 0, by: -1) {
            out.append(alphabet[Int((v >> (UInt64(i) * 5)) & 31)])
            if i == 4 { out.append("-") }
        }
        return out
    }

    public static func verify(signPub: Data, message: Data, signature: Data) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signPub) else { return false }
        return key.isValidSignature(signature, for: message)
    }

    public struct ChainDevice: Sendable {
        public var id: String, noise: Data, sign: Data, issuer: String, certSig: Data
        public init(id: String, noise: Data, sign: Data, issuer: String, certSig: Data) {
            self.id = id; self.noise = noise; self.sign = sign; self.issuer = issuer; self.certSig = certSig
        }
    }

    /// Same walk as the Go and Rust twins.
    public static func verifyChain(_ devices: [String: ChainDevice], id: String, root: String) -> Bool {
        var cur = id
        var seen = Set<String>()
        for _ in 0..<64 {
            guard let d = devices[cur], seen.insert(cur).inserted, deviceID(signPub: d.sign) == d.id,
                  let issuer = devices[d.issuer],
                  verify(signPub: issuer.sign, message: deviceCert(id: d.id, noise: d.noise, sign: d.sign, issuer: d.issuer), signature: d.certSig)
            else { return false }
            if cur == root { return d.issuer == root }
            if d.issuer == cur { return false }
            cur = d.issuer
        }
        return false
    }
}

/// This device's two key pairs. Private keys live only in the Keychain of this device
/// (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, never synced to iCloud).
public struct AccountDeviceKeys: Sendable {
    public let noise: Curve25519.KeyAgreement.PrivateKey
    public let signing: Curve25519.Signing.PrivateKey

    public var noisePub: Data { noise.publicKey.rawRepresentation }
    public var signPub: Data { signing.publicKey.rawRepresentation }
    public var deviceID: String { AccountCerts.deviceID(signPub: signPub) }
    public var approvalCode: String { AccountCerts.approvalCode(signPub: signPub, noisePub: noisePub) }

    public init(noise: Curve25519.KeyAgreement.PrivateKey, signing: Curve25519.Signing.PrivateKey) {
        self.noise = noise
        self.signing = signing
    }

    public func sign(_ message: Data) -> Data { (try? signing.signature(for: message)) ?? Data() }

    /// Device block of every sign-in request: keys, proof bound to the credential, and a
    /// self-signed certificate used only when the account has no device yet.
    public func signInPayload(credential: String, name: String, platform: String) -> [String: String] {
        let pop = sign(AccountCerts.proofOfPossession(purpose: "signin", id: deviceID, nonce: AccountCerts.sha256(Data(credential.utf8))))
        let root = sign(AccountCerts.deviceCert(id: deviceID, noise: noisePub, sign: signPub, issuer: deviceID))
        return [
            "name": name, "platform": platform,
            "noise_pub": AccountB64.encode(noisePub), "sign_pub": AccountB64.encode(signPub),
            "pop_sig": AccountB64.encode(pop), "root_cert_sig": AccountB64.encode(root),
        ]
    }

    static let service = "fondation.account.device-keys"

    /// Outcome of reading this device's identity.
    public enum Load: Sendable {
        case ready(AccountDeviceKeys)
        /// The identity may exist but cannot be read now. Nothing was created or written.
        case unavailable(AccountUnavailableReason)
    }

    /// Loads the keys from the Keychain, or creates and saves them when (and only when) the
    /// Keychain says no identity exists. A read failure (locked, access denied, missing
    /// entitlement, unreadable data, the one login keychain prompt refused) never creates,
    /// writes or deletes anything: the stored identity stays as it is for the next try.
    /// FONDATION_ACCOUNT_KEYS_ACCOUNT lets a test run use its own slot.
    public static func load(secrets: any AccountSecretStore = AccountKeychain.system,
                            account: String = AccountKeychain.currentAccount) -> Load {
        // macOS: data protection keychain, items left by an older version in the login keychain
        // move once (AccountKeychain), with at most one password prompt ever.
        switch secrets.load(service: service, account: account, allowOneTimePrompt: true) {
        case .found(let raw):
            guard let keys = decode(raw) else { return .unavailable(.unreadableIdentity) }
            return .ready(keys)
        case .failed(let status):
            return .unavailable(AccountUnavailableReason(status: status))
        case .abandoned:
            return .unavailable(.loginKeychainPromptDenied)
        case .notFound:
            let keys = AccountDeviceKeys(noise: .init(), signing: .init())
            // Unsaved keys would sign this device in for one launch only, then lose the link.
            guard secrets.write(encode(keys), service: service, account: account) else {
                return .unavailable(.cannotSaveIdentity)
            }
            return .ready(keys)
        }
    }

    /// A new identity, saved over whatever the slot holds. Only for an explicit "Start over"
    /// by the user (AccountStore.startOver), never as a fallback for a failed read.
    static func replace(secrets: any AccountSecretStore, account: String) -> AccountDeviceKeys? {
        let keys = AccountDeviceKeys(noise: .init(), signing: .init())
        return secrets.write(encode(keys), service: service, account: account) ? keys : nil
    }

    static func encode(_ keys: AccountDeviceKeys) -> Data { keys.noise.rawRepresentation + keys.signing.rawRepresentation }

    static func decode(_ raw: Data) -> AccountDeviceKeys? {
        guard raw.count == 64,
              let n = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw.prefix(32)),
              let s = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw.suffix(32)) else { return nil }
        return AccountDeviceKeys(noise: n, signing: s)
    }

    public static func reset() {
        AccountKeychain.delete(service: service, account: AccountKeychain.currentAccount)
    }
}

/// Why the account cannot be read right now. The stored session and identity are kept; the
/// account comes back on its own when the cause goes away (unlock, a correctly signed build).
public enum AccountUnavailableReason: Equatable, Sendable {
    /// Keychain locked or not yet available (before the first unlock after a restart).
    case locked(OSStatus)
    /// The keychain refused this app (access control, authentication cancelled or failed).
    case accessDenied(OSStatus)
    /// This build is not signed with the keychain entitlement (Debug or ad-hoc signature).
    case missingEntitlement
    /// macOS: the identity is in the login keychain and the one password prompt was refused.
    case loginKeychainPromptDenied
    /// The stored identity is present but not valid key material.
    case unreadableIdentity
    /// No identity existed and the new one could not be saved.
    case cannotSaveIdentity
    case keychainError(OSStatus)

    public init(status: OSStatus) {
        switch status {
        case errSecInteractionNotAllowed, errSecNotAvailable: self = .locked(status)
        case errSecAuthFailed, errSecUserCanceled, errSecNoAccessForItem: self = .accessDenied(status)
        case errSecMissingEntitlement: self = .missingEntitlement
        default: self = .keychainError(status)
        }
    }

    public var title: String { "Account unavailable" }

    /// The keychain status behind the reason, when there is one (logs only).
    public var status: OSStatus? {
        switch self {
        case .locked(let s), .accessDenied(let s), .keychainError(let s): return s
        case .missingEntitlement: return errSecMissingEntitlement
        default: return nil
        }
    }

    /// One or two sentences for the account bar menu and the account screens.
    public var explanation: String {
        switch self {
        case .locked:
            return "The keychain is locked. Your account comes back once this device is unlocked."
        case .accessDenied:
            return "The keychain refused access to your account. Your sign-in is kept: try again."
        case .missingEntitlement:
            return "This build cannot read the account keychain (its signature differs from the signed app). Your account is kept for the signed build."
        case .loginKeychainPromptDenied:
            return "Your account identity is in the login keychain and access was not allowed. Start over to sign in again on this device."
        case .unreadableIdentity:
            return "The saved device identity cannot be read. Start over to sign in again on this device."
        case .cannotSaveIdentity:
            return "The keychain did not accept a new device identity. Try again."
        case .keychainError(let s):
            let cause = (SecCopyErrorMessageString(s, nil) as String?) ?? "OSStatus \(s)"
            return "The keychain could not be read (\(cause)). Your sign-in is kept: try again."
        }
    }

    /// Short line under the name in the account bar.
    public var shortLabel: String {
        switch self {
        case .locked: return "Keychain locked"
        case .missingEntitlement: return "This build cannot read the keychain"
        case .loginKeychainPromptDenied, .unreadableIdentity: return "Identity unreadable"
        case .accessDenied: return "Keychain access denied"
        case .cannotSaveIdentity, .keychainError: return "Keychain error"
        }
    }

    /// The cause will not go away by itself: the user may choose to start over (new identity,
    /// sign in again). Never offered when the stored items may still be readable later.
    public var allowsStartOver: Bool {
        switch self {
        case .loginKeychainPromptDenied, .unreadableIdentity: return true
        default: return false
        }
    }
}
