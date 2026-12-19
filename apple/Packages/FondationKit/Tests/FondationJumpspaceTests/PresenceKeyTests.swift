import CryptoKit
import Foundation
import Testing
@testable import FondationKit
@testable import FondationJumpspace

// Preuve de présence (spec 2026-12-17-trusted-device-biometric-design.md) : formats de la clé et
// de la signature, ordre des appels du client, réinscription, fixture lue par le test Rust
// `presence::tests::swift_fixture_verifies`.

/// Démon simulé : enregistre les chemins appelés, répond par un script.
private actor StubDaemon {
    private(set) var calls: [String] = []
    private(set) var bodies: [[String: String]] = []
    private var challenges = 0
    var registered: Bool
    var message: (Int) -> String
    var verifyAnswer: [(Int, String)]

    init(registered: Bool, message: @escaping @Sendable (Int) -> String = StubDaemon.goodMessage,
         verifyAnswer: [(Int, String)] = []) {
        self.registered = registered
        self.message = message
        self.verifyAnswer = verifyAnswer
    }

    static let goodMessage: @Sendable (Int) -> String = { n in "fondation-presence/1\nhost_1\ndev_a\ndesktop\nnonce\(n)" }

    func handle(_ path: String, _ body: [String: String]) -> (status: Int, data: Data) {
        calls.append(path)
        bodies.append(body)
        switch path {
        case "api/presence/challenge":
            challenges += 1
            let json: [String: Any] = ["challenge_id": "c\(challenges)", "message": message(challenges),
                                       "expires_ms": 1, "registered": registered]
            return (200, try! JSONSerialization.data(withJSONObject: json))
        case "api/presence/register":
            registered = true
            return (200, Data(#"{"ok":true}"#.utf8))
        case "api/presence/verify":
            if !verifyAnswer.isEmpty {
                let (status, code) = verifyAnswer.removeFirst()
                return (status, Data(#"{"error":"\#(code)"}"#.utf8))
            }
            return (200, Data(#"{"ok":true}"#.utf8))
        default:
            return (404, Data())
        }
    }
}

/// Clés de test : une clé logicielle, recréée à la demande.
private final class TestKeys: @unchecked Sendable {
    private let lock = NSLock()
    private var current: SoftwarePresenceSigner?
    private(set) var created = 0

    init(existing: SoftwarePresenceSigner? = nil) { current = existing }

    func load() -> (any PresenceSigner)? { lock.withLock { current } }

    func create() throws -> any PresenceSigner {
        lock.withLock {
            created += 1
            let k = SoftwarePresenceSigner()
            current = k
            return k
        }
    }
}

private func client(_ daemon: StubDaemon, _ keys: TestKeys) -> PresenceClient {
    PresenceClient(
        transport: { path, body in await daemon.handle(path, body) },
        loadSigner: { keys.load() },
        createSigner: { try keys.create() }
    )
}

@Suite("Presence key")
struct PresenceKeyTests {
    @Test func softwareSignatureHasDERAndX963Formats() async throws {
        let k = SoftwarePresenceSigner()
        #expect(k.publicKeyX963.count == 65)
        #expect(k.publicKeyX963.first == 0x04)
        let message = Data("fondation-presence/1\nh\nd\ndesktop\nn".utf8)
        let der = try await k.sign(message, reason: "Connect to Mac")
        let sig = try P256.Signing.ECDSASignature(derRepresentation: der)
        let pub = try P256.Signing.PublicKey(x963Representation: k.publicKeyX963)
        #expect(pub.isValidSignature(sig, for: message))
    }

    @Test func base64URLHasNoPadding() {
        #expect(PresenceClient.base64URL(Data([0xFB, 0xFF])) == "-_8")
        #expect(PresenceClient.base64URL(Data([0, 0, 0])) == "AAAA")
    }

    @Test func proveRefusesAForeignMessage() async {
        let daemon = StubDaemon(registered: true, message: { _ in "other/1\nhost_1\ndev_a\ndesktop\nn" })
        let keys = TestKeys(existing: SoftwarePresenceSigner())
        await #expect(throws: PresenceError.server("bad_challenge")) {
            _ = try await client(daemon, keys).prove(purpose: "desktop", macName: "Mac")
        }
        // Un message pour un autre usage non plus.
        let other = StubDaemon(registered: true, message: { _ in "fondation-presence/1\nhost_1\ndev_a\nfiles\nn" })
        await #expect(throws: PresenceError.server("bad_challenge")) {
            _ = try await client(other, keys).prove(purpose: "desktop", macName: "Mac")
        }
        #expect(await daemon.calls == ["api/presence/challenge"])
    }

    @Test func proveRegistersFirstThenSignsAFreshChallenge() async throws {
        let daemon = StubDaemon(registered: false)
        let keys = TestKeys()
        let token = try await client(daemon, keys).prove(purpose: "desktop", macName: "Mac")
        #expect(await daemon.calls == ["api/presence/challenge", "api/presence/register", "api/presence/challenge"])
        #expect(token.hasPrefix("c2."))
        #expect(keys.created == 1)
        // L'inscription envoie la clé publique de la clé créée, signée sur le premier défi.
        let register = await daemon.bodies[1]
        #expect(register["challenge_id"] == "c1")
        let pub = try #require(keys.load()).publicKeyX963
        #expect(register["public_key"] == PresenceClient.base64URL(pub))
        // Le jeton du flux porte une signature valide du second message.
        let sigB64 = String(token.dropFirst(3))
        let der = try #require(PresenceClient.dataFromBase64URL(sigB64))
        let sig = try P256.Signing.ECDSASignature(derRepresentation: der)
        let key = try P256.Signing.PublicKey(x963Representation: pub)
        #expect(key.isValidSignature(sig, for: Data(StubDaemon.goodMessage(2).utf8)))
    }

    @Test func proveWithAKnownKeyVerifiesThenSignsAFreshChallenge() async throws {
        let daemon = StubDaemon(registered: true)
        let keys = TestKeys(existing: SoftwarePresenceSigner())
        let token = try await client(daemon, keys).prove(purpose: "desktop", macName: "Mac")
        #expect(await daemon.calls == ["api/presence/challenge", "api/presence/verify", "api/presence/challenge"])
        #expect(token.hasPrefix("c2."))
        #expect(keys.created == 0)
    }

    @Test func proveReEnrollsOnceAfterNoKey() async throws {
        let daemon = StubDaemon(registered: true, verifyAnswer: [(401, "no_key")])
        let old = SoftwarePresenceSigner()
        let keys = TestKeys(existing: old)
        let token = try await client(daemon, keys).prove(purpose: "desktop", macName: "Mac")
        #expect(await daemon.calls == ["api/presence/challenge", "api/presence/verify",
                                       "api/presence/challenge", "api/presence/register", "api/presence/challenge"])
        #expect(keys.created == 1)
        #expect(keys.load()?.publicKeyX963 != old.publicKeyX963)
        #expect(token.hasPrefix("c3."))
    }

    @Test func proveReEnrollsOnlyOnce() async {
        // `bad_signature` à la vérification, puis le démon refuse encore : pas de boucle.
        let daemon = StubDaemon(registered: true, verifyAnswer: [(401, "bad_signature")])
        let keys = TestKeys(existing: SoftwarePresenceSigner())
        let c = PresenceClient(
            transport: { path, body in
                if path == "api/presence/register" { return (401, Data(#"{"error":"bad_signature"}"#.utf8)) }
                return await daemon.handle(path, body)
            },
            loadSigner: { keys.load() },
            createSigner: { try keys.create() }
        )
        await #expect(throws: PresenceError.server("bad_signature")) {
            _ = try await c.prove(purpose: "desktop", macName: "Mac")
        }
        #expect(keys.created == 1)
    }

    @Test func canceledFaceIDStopsBeforeAnyRegistration() async {
        let daemon = StubDaemon(registered: false)
        let c = PresenceClient(
            transport: { path, body in await daemon.handle(path, body) },
            loadSigner: { CancelingSigner() },
            createSigner: { CancelingSigner() }
        )
        await #expect(throws: PresenceError.canceled) {
            _ = try await c.prove(purpose: "desktop", macName: "Mac")
        }
        #expect(await daemon.calls == ["api/presence/challenge"])
    }

    @Test func reasonNamesTheMac() {
        #expect(PresenceClient.reason(macName: "Studio") == "Connect to Studio")
        #expect(PresenceClient.reason(macName: "  ") == "Connect to your Mac")
    }

    /// Écrit la fixture lue par `presence::tests::swift_fixture_verifies` (Rust), une fois :
    /// `TEST_RUNNER_PRESENCE_WRITE_FIXTURE=1 xcodebuild test ...`.
    @Test func writesFixture() async throws {
        guard ProcessInfo.processInfo.environment["PRESENCE_WRITE_FIXTURE"] != nil else { return }
        let k = SoftwarePresenceSigner()
        let message = "fondation-presence/1\nhost_fixture\ndev_fixture\ndesktop\nAAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
        let der = try await k.sign(Data(message.utf8), reason: "Connect to Mac")
        let json: [String: String] = [
            "host_id": "host_fixture",
            "device_id": "dev_fixture",
            "purpose": "desktop",
            "message": message,
            "public_key": PresenceClient.base64URL(k.publicKeyX963),
            "signature": PresenceClient.base64URL(der),
        ]
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("crates/fondation-remote/tests/fixtures/presence_v1.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
        try (data + Data("\n".utf8)).write(to: url)
    }
}

/// Le flux du bureau à distance prouve la présence à travers Fondation Connect seulement.
@Suite("Desktop stream presence")
@MainActor
struct DesktopStreamPresenceTests {
    @Test func desktopStreamAddsPresenceOnlyOnConnect() async throws {
        let tunnel = URL(string: "http://127.0.0.1:51234")!
        let local = URL(string: "http://127.0.0.1:7433")!
        let lan = URL(string: "http://192.168.1.10:51234")!
        // Seul le port du tunnel est un Mac du compte.
        let lookup: (Int) -> String? = { $0 == 51234 ? "host_1" : nil }
        let proofs = ProofCounter()
        for (base, expected) in [(tunnel, true), (local, false), (lan, false)] {
            let host = DesktopStream.connectHost(base: base, lookup: lookup)
            #expect((host != nil) == expected)
            let prover: DesktopStream.Prover? = host == nil ? nil : { @Sendable in await proofs.next() }
            let s = DesktopStream(session: .shared, base: base, device: "Q", prover: prover)
            let url = try #require(try await s.connectURL())
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let presence = items.first { $0.name == "presence" }?.value
            #expect((presence != nil) == expected, "\(base)")
            if expected { #expect(presence == "c1.sig1") }
        }
        #expect(await proofs.count == 1)
    }

    @Test func notConnectedOffersTryAgain() {
        let r = DesktopStream.EndReason.notConnected("Face ID was canceled.")
        #expect(r.title == "Not connected")
        #expect(r.canRetry)
        #expect(!r.asksAgain)
    }
}

private actor ProofCounter {
    private(set) var count = 0
    func next() -> String {
        count += 1
        return "c\(count).sig\(count)"
    }
}

/// Signataire dont Face ID est annulé.
private struct CancelingSigner: PresenceSigner {
    var publicKeyX963: Data { Data([0x04] + [UInt8](repeating: 1, count: 64)) }
    func sign(_ message: Data, reason: String) async throws -> Data { throw PresenceError.canceled }
}
