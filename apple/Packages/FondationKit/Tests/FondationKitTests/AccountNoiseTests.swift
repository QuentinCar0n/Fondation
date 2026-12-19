import CryptoKit
import Foundation
import Testing
@testable import FondationKit

// Vector produced by snow (crates/fondation-remote/src/cloud_relay/tests.rs, noise_vector_for_swift).
// Fixed test-only keys: initiator static [1;32], ephemeral [2;32], responder static [3;32].
private let vector = "ce8d3ad1ccb633ec7b70c17814a5c76ecd029685050d344745ba05870e587d59d5ea48b87c259312e4124f5b8ab09dbabfeeac5b1a722c5a59f272aaf50460067c658a409f5c68769b961a1939cb18a543baa574e386f258f0b34bc3ce9f1439ac5353c1b8|ac01b2209e86354fb853237b5de0f4fab13c7fcbf433a61c019369617fecf10bac34d919c3d6d9886fc17bf82f5c4aa230cdba6620839df791e9ed080152f9|c4ce95c3f9e087bfa9f3440e45c59a8c64548896".split(separator: "|").map { hex(String($0)) }

private func hex(_ s: String) -> Data {
    var d = Data()
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        d.append(UInt8(s[i..<j], radix: 16)!)
        i = j
    }
    return d
}

@Test func noiseInitiatorMatchesSnow() throws {
    let s = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 1, count: 32))
    let e = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 2, count: 32))
    let rs = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 3, count: 32)).publicKey.rawRepresentation
    var hs = try NoiseIKInitiator(staticKey: s, remoteStatic: rs, prologue: Data("fondation-relay/1\nhost_test\ndev_test".utf8), ephemeral: e)
    let m1 = try hs.writeMessage1(payload: Data("hello".utf8))
    #expect(m1 == vector[0])
    var (payload, _, receive) = try hs.readMessage2(vector[1])
    #expect(String(decoding: payload, as: UTF8.self) == "{\"status\":\"ok\"}")
    let ping = try receive.decrypt(vector[2])
    #expect(String(decoding: ping, as: UTF8.self) == "ping")
    // A replayed transport frame fails (the counter moved on).
    #expect(throws: (any Error).self) { try receive.decrypt(vector[2]) }
    payload = Data()
}

@Test func certificatesMatchTheServiceVectors() {
    let sign = Data((0..<32).map { UInt8($0) })
    let noise = Data((0..<32).map { UInt8(255 - $0) })
    #expect(AccountCerts.approvalCode(signPub: sign, noisePub: noise) == "QYBE-BVNM")
    #expect(AccountCerts.deviceID(signPub: sign) == "dev_630dcd2966c4336691125448")
}
