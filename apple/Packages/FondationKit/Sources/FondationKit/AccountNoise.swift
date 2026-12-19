import CryptoKit
import Foundation

// Noise_IK_25519_ChaChaPoly_SHA256, initiator side only, built on CryptoKit.
// Spec: https://noiseprotocol.org/noise.html (revision 34). The responder is `snow` in
// fondationd; interop is pinned by AccountNoiseTests with vectors produced by snow.

public enum AccountNoiseError: Error { case handshake, decrypt, nonceExhausted }

/// One direction of a Noise transport: ChaChaPoly with a 64-bit counter nonce.
public struct NoiseCipher: Sendable {
    let key: SymmetricKey
    var n: UInt64 = 0

    init(_ key: SymmetricKey) { self.key = key }

    static func nonce(_ n: UInt64) -> ChaChaPoly.Nonce {
        var bytes = [UInt8](repeating: 0, count: 12)
        withUnsafeBytes(of: n.littleEndian) { for (i, b) in $0.enumerated() { bytes[4 + i] = b } }
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    public mutating func encrypt(_ plain: Data, ad: Data = Data()) throws -> Data {
        guard n < UInt64.max else { throw AccountNoiseError.nonceExhausted }
        let box = try ChaChaPoly.seal(plain, using: key, nonce: Self.nonce(n), authenticating: ad)
        n += 1
        return box.ciphertext + box.tag
    }

    public mutating func decrypt(_ cipher: Data, ad: Data = Data()) throws -> Data {
        guard cipher.count >= 16, n < UInt64.max else { throw AccountNoiseError.decrypt }
        let box = try ChaChaPoly.SealedBox(nonce: Self.nonce(n), ciphertext: cipher.dropLast(16), tag: cipher.suffix(16))
        guard let plain = try? ChaChaPoly.open(box, using: key, authenticating: ad) else { throw AccountNoiseError.decrypt }
        n += 1
        return plain
    }
}

/// Handshake state of the initiator.
public struct NoiseIKInitiator {
    var ck: Data
    var h: Data
    var k: SymmetricKey?
    var n: UInt64 = 0
    let s: Curve25519.KeyAgreement.PrivateKey
    let e: Curve25519.KeyAgreement.PrivateKey
    let rs: Curve25519.KeyAgreement.PublicKey
    public private(set) var remoteEphemeral: Data?

    public static let protocolName = "Noise_IK_25519_ChaChaPoly_SHA256"

    /// `ephemeral` is only for test vectors; production always draws a fresh key.
    public init(staticKey: Curve25519.KeyAgreement.PrivateKey, remoteStatic: Data, prologue: Data,
                ephemeral: Curve25519.KeyAgreement.PrivateKey? = nil) throws {
        guard let rs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: remoteStatic) else { throw AccountNoiseError.handshake }
        let name = Data(Self.protocolName.utf8) // exactly 32 bytes = HASHLEN, used as is
        self.h = name
        self.ck = name
        self.s = staticKey
        self.e = ephemeral ?? .init()
        self.rs = rs
        mixHash(prologue)
        mixHash(remoteStatic)
    }

    mutating func mixHash(_ d: Data) { h = Data(SHA256.hash(data: h + d)) }

    static func hkdf(_ ck: Data, _ ikm: Data) -> (Data, Data) {
        let temp = Data(HMAC<SHA256>.authenticationCode(for: ikm, using: SymmetricKey(data: ck)))
        let o1 = Data(HMAC<SHA256>.authenticationCode(for: Data([1]), using: SymmetricKey(data: temp)))
        let o2 = Data(HMAC<SHA256>.authenticationCode(for: o1 + Data([2]), using: SymmetricKey(data: temp)))
        return (o1, o2)
    }

    mutating func mixKey(_ ikm: Data) {
        let (a, b) = Self.hkdf(ck, ikm)
        ck = a
        k = SymmetricKey(data: b)
        n = 0
    }

    static func dh(_ priv: Curve25519.KeyAgreement.PrivateKey, _ pub: Curve25519.KeyAgreement.PublicKey) throws -> Data {
        let secret = try priv.sharedSecretFromKeyAgreement(with: pub)
        return secret.withUnsafeBytes { Data($0) }
    }

    mutating func encryptAndHash(_ plain: Data) throws -> Data {
        guard let k else { mixHash(plain); return plain }
        let box = try ChaChaPoly.seal(plain, using: k, nonce: NoiseCipher.nonce(n), authenticating: h)
        n += 1
        let c = box.ciphertext + box.tag
        mixHash(c)
        return c
    }

    mutating func decryptAndHash(_ c: Data) throws -> Data {
        guard let k else { mixHash(c); return c }
        guard c.count >= 16 else { throw AccountNoiseError.decrypt }
        let box = try ChaChaPoly.SealedBox(nonce: NoiseCipher.nonce(n), ciphertext: c.dropLast(16), tag: c.suffix(16))
        guard let p = try? ChaChaPoly.open(box, using: k, authenticating: h) else { throw AccountNoiseError.decrypt }
        n += 1
        mixHash(c)
        return p
    }

    /// -> e, es, s, ss
    public mutating func writeMessage1(payload: Data) throws -> Data {
        let epub = e.publicKey.rawRepresentation
        mixHash(epub)
        mixKey(try Self.dh(e, rs))
        let encS = try encryptAndHash(s.publicKey.rawRepresentation)
        mixKey(try Self.dh(s, rs))
        let encP = try encryptAndHash(payload)
        return epub + encS + encP
    }

    /// <- e, ee, se. Returns the payload and the transport ciphers (send, receive).
    public mutating func readMessage2(_ msg: Data) throws -> (payload: Data, send: NoiseCipher, receive: NoiseCipher) {
        guard msg.count >= 32 + 16, let re = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: msg.prefix(32)) else {
            throw AccountNoiseError.handshake
        }
        remoteEphemeral = msg.prefix(32)
        mixHash(Data(msg.prefix(32)))
        mixKey(try Self.dh(e, re))
        mixKey(try Self.dh(s, re))
        let payload = try decryptAndHash(Data(msg.dropFirst(32)))
        let (k1, k2) = Self.hkdf(ck, Data())
        return (payload, NoiseCipher(SymmetricKey(data: k1)), NoiseCipher(SymmetricKey(data: k2)))
    }
}
