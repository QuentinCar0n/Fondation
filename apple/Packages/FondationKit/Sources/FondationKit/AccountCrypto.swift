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

    /// T3 format: first 40 bits of a SHA-256, Crockford base32, "XXXX-XXXX".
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

    /// Loads the keys from the Keychain or creates them once. FONDATION_ACCOUNT_KEYS_ACCOUNT
    /// lets a test run use its own slot.
    public static func loadOrCreate() -> AccountDeviceKeys {
        let account = ProcessInfo.processInfo.environment["FONDATION_ACCOUNT_KEYS_ACCOUNT"] ?? "default"
        if let raw = AccountKeychain.read(service: service, account: account), raw.count == 64,
           let n = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw.prefix(32)),
           let s = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw.suffix(32)) {
            return AccountDeviceKeys(noise: n, signing: s)
        }
        let keys = AccountDeviceKeys(noise: .init(), signing: .init())
        AccountKeychain.write(keys.noise.rawRepresentation + keys.signing.rawRepresentation, service: service, account: account)
        return keys
    }

    public static func reset() {
        let account = ProcessInfo.processInfo.environment["FONDATION_ACCOUNT_KEYS_ACCOUNT"] ?? "default"
        AccountKeychain.delete(service: service, account: account)
    }
}

/// Minimal Keychain wrapper (generic passwords, this device only).
public enum AccountKeychain {
    public static func read(service: String, account: String) -> Data? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    @discardableResult
    public static func write(_ data: Data, service: String, account: String) -> Bool {
        delete(service: service, account: account)
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    public static func delete(service: String, account: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
    }
}
