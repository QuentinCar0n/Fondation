import CryptoKit
import Foundation
import LocalAuthentication
import Security

// Preuve de présence (spec 2026-12-17-trusted-device-biometric-design.md, 3.1 et 3.2) : une clé
// P-256 du Secure Enclave, utilisable seulement après Face ID, Touch ID ou le code de l'appareil,
// signe un défi du Mac avant une session sensible (bureau à distance). Le Mac vérifie la
// signature : plus de clic sur le Mac pour un appareil appairé.
//
// - Message signé : UTF-8, lignes jointes par `\n`, sans `\n` final : `fondation-presence/1`,
//   hôte, appareil, usage, nonce. Signature ECDSA P-256 sur SHA-256, DER, base64url sans
//   remplissage. Clé publique X9.63 non compressée (65 octets), base64url sans remplissage.
// - Routes du démon (tunnel Fondation Connect seulement) : `POST /api/presence/challenge`,
//   `/register`, `/verify`.
// - Jamais de clé, de nonce ni de signature dans un journal.

/// Signe un défi de présence. La clé privée ne quitte jamais son support.
public protocol PresenceSigner: Sendable {
    /// Clé publique X9.63 non compressée (65 octets, `0x04` en tête).
    var publicKeyX963: Data { get }
    /// Signature DER du message. Peut demander Face ID ou Touch ID, avec `reason`.
    func sign(_ message: Data, reason: String) async throws -> Data
}

public enum PresenceError: Error, Equatable, Sendable {
    /// Face ID ou Touch ID annulé ou raté : rien n'est envoyé au Mac.
    case canceled
    /// Pas de biométrie ni de code sur l'appareil, ou pas de Secure Enclave.
    case unavailable
    /// Refus ou réponse inattendue du démon (code d'erreur du démon, ou `bad_challenge`).
    case server(String)
}

// MARK: - Clé logicielle (tests)

/// Clé P-256 en mémoire, sans biométrie : pour les tests.
public struct SoftwarePresenceSigner: PresenceSigner {
    private let key: P256.Signing.PrivateKey

    public init(key: P256.Signing.PrivateKey = .init()) { self.key = key }

    public var publicKeyX963: Data { key.publicKey.x963Representation }

    public func sign(_ message: Data, reason: String) async throws -> Data {
        try key.signature(for: message).derRepresentation
    }
}

// MARK: - Secure Enclave

/// Clé du Secure Enclave, une par Mac (`com.ultra.fondation.presence.<hostId>`). Son blob
/// chiffré (`dataRepresentation`, inutilisable hors de ce Secure Enclave) est rangé dans le
/// trousseau, cet appareil seulement, accessible une fois l'appareil déverrouillé.
///
/// Contrôle d'accès : `[.privateKeyUsage, .biometryCurrentSet, .or, .devicePasscode]`. Un
/// changement de biométrie invalide la clé ; le client en crée une autre et la réinscrit.
/// Un seul Face ID par connexion : le contexte évalué sert aux signatures qui suivent
/// (inscription puis défi du flux).
///
/// Simulateur : pas de Secure Enclave. Une clé logicielle rangée au trousseau, débloquée par
/// `LAContext` (Face ID simulé), garde le même parcours.
public struct SecureEnclavePresenceSigner: PresenceSigner {
    public let tag: String
    public let publicKeyX963: Data
    private let blob: Data
    private let context: PresenceAuthContext

    static let service = "com.ultra.fondation.presence"

    /// Étiquette de la clé pour un Mac.
    public static func tag(hostId: String) -> String { "\(service).\(hostId)" }

    /// La clé déjà créée pour cette étiquette, ou `nil`.
    public static func load(tag: String) -> SecureEnclavePresenceSigner? {
        guard let blob = PresenceKeychain.read(tag: tag), let pub = publicKey(blob) else { return nil }
        return SecureEnclavePresenceSigner(tag: tag, publicKeyX963: pub, blob: blob, context: PresenceAuthContext())
    }

    /// Crée une clé et remplace celle de l'étiquette.
    public static func create(tag: String) throws -> SecureEnclavePresenceSigner {
        #if targetEnvironment(simulator)
        let blob = P256.Signing.PrivateKey().rawRepresentation
        #else
        guard SecureEnclave.isAvailable else { throw PresenceError.unavailable }
        var cfError: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [.privateKeyUsage, .biometryCurrentSet, .or, .devicePasscode], &cfError)
        else { throw PresenceError.unavailable }
        let blob: Data
        do {
            blob = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access).dataRepresentation
        } catch {
            throw PresenceError.unavailable
        }
        #endif
        guard let pub = publicKey(blob), PresenceKeychain.write(blob, tag: tag) else { throw PresenceError.unavailable }
        return SecureEnclavePresenceSigner(tag: tag, publicKeyX963: pub, blob: blob, context: PresenceAuthContext())
    }

    /// Supprime la clé de l'étiquette.
    public static func remove(tag: String) { PresenceKeychain.delete(tag: tag) }

    private static func publicKey(_ blob: Data) -> Data? {
        #if targetEnvironment(simulator)
        return (try? P256.Signing.PrivateKey(rawRepresentation: blob))?.publicKey.x963Representation
        #else
        // Lire la clé publique ne demande pas d'authentification.
        return (try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob))?.publicKey.x963Representation
        #endif
    }

    public func sign(_ message: Data, reason: String) async throws -> Data {
        let ctx = try await context.evaluated(reason: reason)
        #if targetEnvironment(simulator)
        _ = ctx
        let key = try P256.Signing.PrivateKey(rawRepresentation: blob)
        return try key.signature(for: message).derRepresentation
        #else
        let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob, authenticationContext: ctx)
        return try key.signature(for: message).derRepresentation
        #endif
    }
}

/// Contexte `LAContext` évalué une fois (Face ID), puis réutilisé par les signatures suivantes
/// du même signataire.
final class PresenceAuthContext: @unchecked Sendable {
    private let lock = NSLock()
    private var ready: LAContext?

    func evaluated(reason: String) async throws -> LAContext {
        if let ctx = lock.withLock({ ready }) { return ctx }
        let ctx = LAContext()
        ctx.localizedReason = reason
        do {
            #if targetEnvironment(simulator)
            _ = try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            #else
            var cfError: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                [.privateKeyUsage, .biometryCurrentSet, .or, .devicePasscode], &cfError)
            else { throw PresenceError.unavailable }
            _ = try await ctx.evaluateAccessControl(access, operation: .useKeySign, localizedReason: reason)
            #endif
        } catch {
            throw Self.map(error)
        }
        lock.withLock { ready = ctx }
        return ctx
    }

    /// Annulation ou échec de Face ID : `canceled`. Pas de biométrie ni de code : `unavailable`.
    static func map(_ error: Error) -> Error {
        if error is PresenceError { return error }
        guard let la = error as? LAError else { return error }
        switch la.code {
        case .userCancel, .appCancel, .systemCancel, .authenticationFailed, .userFallback:
            return PresenceError.canceled
        case .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet, .biometryLockout:
            return PresenceError.unavailable
        default:
            return error
        }
    }
}

/// Blob de la clé de présence au trousseau : mot de passe générique, cet appareil seulement,
/// jamais synchronisé, lisible une fois l'appareil déverrouillé.
enum PresenceKeychain {
    private static func query(_ tag: String) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SecureEnclavePresenceSigner.service,
            kSecAttrAccount as String: tag,
        ]
        #if os(macOS)
        q[kSecUseDataProtectionKeychain as String] = true
        #endif
        return q
    }

    static func read(tag: String) -> Data? {
        var q = query(tag)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    static func write(_ data: Data, tag: String) -> Bool {
        delete(tag: tag)
        var q = query(tag)
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func delete(tag: String) {
        SecItemDelete(query(tag) as CFDictionary)
    }
}

// MARK: - Client

/// Preuve de présence auprès du démon, avant d'ouvrir un flux sensible.
///
/// Ordre :
/// 1. `POST /api/presence/challenge` ; le message doit commencer par `fondation-presence/1` et
///    porter l'usage demandé en quatrième ligne.
/// 2. Pas de clé connue du démon (`registered == false`) ou pas de clé ici : signature et
///    `POST /api/presence/register`, puis un nouveau défi.
///    Clé connue : signature et `POST /api/presence/verify`, puis un nouveau défi. Le démon
///    répond `no_key` ou `bad_signature` (ou la clé locale ne signe plus, biométrie changée) :
///    nouvelle clé, inscription, une seule fois.
/// 3. Signature du dernier défi : le jeton `<challenge_id>.<signature>` part avec le flux
///    (`presence=`). Le même Face ID couvre les deux signatures.
public struct PresenceClient: Sendable {
    /// Requête `POST` JSON vers le démon (chemin relatif à l'URL de base) : statut et corps.
    public typealias Transport = @Sendable (_ path: String, _ body: [String: String]) async throws -> (status: Int, data: Data)

    let transport: Transport
    let loadSigner: @Sendable () -> (any PresenceSigner)?
    let createSigner: @Sendable () throws -> any PresenceSigner

    public init(transport: @escaping Transport,
                loadSigner: @escaping @Sendable () -> (any PresenceSigner)?,
                createSigner: @escaping @Sendable () throws -> any PresenceSigner) {
        self.transport = transport
        self.loadSigner = loadSigner
        self.createSigner = createSigner
    }

    /// Client sur la clé du Secure Enclave de ce Mac.
    public init(hostId: String, transport: @escaping Transport) {
        let tag = SecureEnclavePresenceSigner.tag(hostId: hostId)
        self.init(transport: transport,
                  loadSigner: { SecureEnclavePresenceSigner.load(tag: tag) },
                  createSigner: { try SecureEnclavePresenceSigner.create(tag: tag) })
    }

    /// Nom de la vérification de cet appareil : Face ID, Touch ID, Optic ID ou le code.
    public static var biometryName: String {
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch ctx.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "The passcode check"
        }
    }

    /// Texte de Face ID : « Connect to <Mac> ».
    public static func reason(macName: String) -> String {
        let n = macName.trimmingCharacters(in: .whitespacesAndNewlines)
        return "Connect to \(n.isEmpty ? "your Mac" : n)"
    }

    /// Jeton `<challenge_id>.<signature_b64url>` pour le flux.
    public func prove(purpose: String, macName: String) async throws -> String {
        let reason = Self.reason(macName: macName)
        let first = try await challenge(purpose)
        var signer: any PresenceSigner
        if let known = loadSigner() {
            signer = known
            do {
                try await answer(first.registered ? "api/presence/verify" : "api/presence/register",
                                 signer, first, reason, register: !first.registered)
            } catch let e as PresenceError where Self.needsNewKey(e) {
                // Clé inconnue du démon ou qui ne signe plus ici : une nouvelle, une seule fois.
                signer = try createSigner()
                try await answer("api/presence/register", signer, try await challenge(purpose), reason, register: true)
            }
        } else {
            signer = try createSigner()
            try await answer("api/presence/register", signer, first, reason, register: true)
        }
        let last = try await challenge(purpose)
        let sig = try await sign(signer, last.message, reason)
        return "\(last.id).\(Self.base64URL(sig))"
    }

    /// Le démon ne connaît pas (ou plus) cette clé, ou elle ne signe plus ici.
    static func needsNewKey(_ e: PresenceError) -> Bool {
        e == .server("no_key") || e == .server("bad_signature") || e == .server("key_invalid")
    }

    private struct Challenge {
        var id: String
        var message: String
        var registered: Bool
    }

    private func challenge(_ purpose: String) async throws -> Challenge {
        let (status, data) = try await transport("api/presence/challenge", ["purpose": purpose])
        guard status == 200 else { throw PresenceError.server(Self.code(data, status: status)) }
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = o["challenge_id"] as? String, !id.isEmpty,
              let message = o["message"] as? String
        else { throw PresenceError.server("bad_challenge") }
        let lines = message.split(separator: "\n", omittingEmptySubsequences: false)
        guard message.hasPrefix("fondation-presence/1\n"), lines.count == 5, lines[3] == purpose
        else { throw PresenceError.server("bad_challenge") }
        return Challenge(id: id, message: message, registered: o["registered"] as? Bool ?? false)
    }

    private func answer(_ path: String, _ signer: any PresenceSigner, _ c: Challenge, _ reason: String,
                        register: Bool) async throws {
        let sig = try await sign(signer, c.message, reason)
        var body = ["challenge_id": c.id, "signature": Self.base64URL(sig)]
        if register { body["public_key"] = Self.base64URL(signer.publicKeyX963) }
        let (status, data) = try await transport(path, body)
        guard status == 200 else { throw PresenceError.server(Self.code(data, status: status)) }
    }

    /// Annulation et absence de biométrie remontent telles quelles ; une clé qui ne signe plus
    /// (biométrie changée) devient `key_invalid`, pour une nouvelle clé.
    private func sign(_ signer: any PresenceSigner, _ message: String, _ reason: String) async throws -> Data {
        do {
            return try await signer.sign(Data(message.utf8), reason: reason)
        } catch let e as PresenceError {
            throw e
        } catch {
            if case let mapped as PresenceError = PresenceAuthContext.map(error) { throw mapped }
            throw PresenceError.server("key_invalid")
        }
    }

    private static func code(_ data: Data, status: Int) -> String {
        if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let e = o["error"] as? String {
            return e
        }
        return "http_\(status)"
    }

    static func base64URL(_ d: Data) -> String {
        d.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func dataFromBase64URL(_ s: String) -> Data? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return Data(base64Encoded: b)
    }
}
