import Foundation
import Security
import Testing
@testable import FondationKit

/// A keychain read failure is never "signed out": nothing is created, written or deleted, the
/// store says "unavailable" and recovers on a later read. Uses a fake secret store only: no
/// real keychain item is ever read, written or deleted.
@MainActor
struct AccountUnavailableTests {
    static let keysService = "fondation.account.device-keys"
    static let sessionService = "fondation.account.session"

    final class FakeSecrets: AccountSecretStore, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String: AccountKeychain.Lookup] = [:]
        private var _writes: [String] = []
        private var _deletes: [String] = []
        var writeSucceeds = true
        var ephemeral = false

        var writes: [String] { lock.withLock { _writes } }
        var deletes: [String] { lock.withLock { _deletes } }

        func set(_ service: String, _ lookup: AccountKeychain.Lookup) { lock.withLock { items[service] = lookup } }
        func load(service: String, account: String, allowOneTimePrompt: Bool) -> AccountKeychain.Lookup {
            lock.withLock { items[service] ?? .notFound }
        }
        func write(_ data: Data, service: String, account: String) -> Bool {
            lock.withLock {
                _writes.append(service)
                if writeSucceeds { items[service] = .found(data) }
                return writeSucceeds
            }
        }
        func delete(service: String, account: String) {
            lock.withLock {
                _deletes.append(service)
                items[service] = nil
            }
        }
        func isEphemeral(account: String) -> Bool { ephemeral }
    }

    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("account-unavailable-\(UUID().uuidString)", isDirectory: true)
    let serviceURL = URL(string: "http://127.0.0.1:9")!

    func makeStore(_ fake: FakeSecrets) -> AccountStore {
        AccountStore(serviceURL: serviceURL, launch: AccountStore.readSecrets(fake, account: "default"),
                     secrets: fake, snapshotFolder: folder, autoRetry: false)
    }

    static func session(for keys: AccountDeviceKeys) throws -> Data {
        try JSONEncoder().encode(AccountSession(accessToken: "access", refreshToken: "refresh", expiresIn: 3600,
                                                accountID: "acct_1", deviceID: keys.deviceID, deviceStatus: "approved",
                                                approvalCode: nil, obtainedAt: Date()))
    }

    /// A signed-in device: keys plus a session bound to them.
    static func signedIn() throws -> (FakeSecrets, AccountDeviceKeys) {
        let keys = AccountDeviceKeys(noise: .init(), signing: .init())
        let fake = FakeSecrets()
        fake.set(keysService, .found(AccountDeviceKeys.encode(keys)))
        fake.set(sessionService, .found(try session(for: keys)))
        return (fake, keys)
    }

    /// The profile cache the app writes after a refresh, in the test folder.
    func writeSnapshot(deviceID: String, name: String) throws {
        let profile: [String: Any] = [
            "id": "acct_1", "display_name": name, "email": "ada@example.com", "root_device_id": deviceID,
            "root_fingerprint": "", "identities": [Any](),
            "device": ["id": deviceID, "status": "approved", "approval_code": "ABCD-EFGH"],
        ]
        let snap: [String: Any] = ["deviceID": deviceID, "serviceURL": serviceURL.absoluteString, "profile": profile,
                                   "devices": [Any](), "hosts": [Any]()]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: snap).write(to: folder.appendingPathComponent("session-cache-default.json"))
    }

    var snapshotExists: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent("session-cache-default.json").path) }

    // MARK: notFound

    @Test func notFoundCreatesAndSavesKeysOnce() {
        let fake = FakeSecrets()
        guard case .ready(let first) = AccountDeviceKeys.load(secrets: fake, account: "default") else {
            Issue.record("expected new keys"); return
        }
        #expect(fake.writes == [Self.keysService])
        guard case .ready(let again) = AccountDeviceKeys.load(secrets: fake, account: "default") else {
            Issue.record("expected saved keys"); return
        }
        #expect(again.deviceID == first.deviceID)
        #expect(fake.writes == [Self.keysService])
        #expect(fake.deletes.isEmpty)
    }

    @Test func noSessionIsSignedOutAndAvailable() {
        let fake = FakeSecrets()
        let store = makeStore(fake)
        #expect(store.unavailable == nil)
        #expect(!store.isSignedIn)
        #expect(fake.writes == [Self.keysService])
        #expect(fake.deletes.isEmpty)
    }

    @Test func savedSessionSignsIn() throws {
        let (fake, keys) = try Self.signedIn()
        let store = makeStore(fake)
        #expect(store.unavailable == nil)
        #expect(store.isSignedIn)
        #expect(store.keys.deviceID == keys.deviceID)
        #expect(fake.writes.isEmpty)
    }

    @Test func newKeysThatCannotBeSavedAreNotUsed() {
        let fake = FakeSecrets()
        fake.writeSucceeds = false
        let store = makeStore(fake)
        #expect(store.unavailable == .cannotSaveIdentity)
        #expect(!store.isSignedIn)
    }

    // MARK: Failures

    nonisolated static let failures: [(OSStatus, AccountUnavailableReason)] = [
        (errSecInteractionNotAllowed, .locked(errSecInteractionNotAllowed)),
        (errSecNotAvailable, .locked(errSecNotAvailable)),
        (errSecAuthFailed, .accessDenied(errSecAuthFailed)),
        (errSecUserCanceled, .accessDenied(errSecUserCanceled)),
        (errSecNoAccessForItem, .accessDenied(errSecNoAccessForItem)),
        (errSecMissingEntitlement, .missingEntitlement),
        (errSecDecode, .keychainError(errSecDecode)),
        (errSecIO, .keychainError(errSecIO)),
    ]

    @Test(arguments: failures.indices)
    func keyReadFailureIsUnavailableAndTouchesNothing(_ i: Int) throws {
        let (status, reason) = Self.failures[i]
        let (fake, keys) = try Self.signedIn()
        fake.set(Self.keysService, .failed(status))
        let store = makeStore(fake)
        #expect(store.unavailable == reason)
        #expect(!store.isSignedIn)
        #expect(store.keys.deviceID != keys.deviceID)
        #expect(!reason.allowsStartOver)
        #expect(fake.writes.isEmpty)
        #expect(fake.deletes.isEmpty)
    }

    @Test(arguments: failures.indices)
    func sessionReadFailureIsUnavailableAndTouchesNothing(_ i: Int) throws {
        let (status, reason) = Self.failures[i]
        let (fake, keys) = try Self.signedIn()
        fake.set(Self.sessionService, .failed(status))
        let store = makeStore(fake)
        #expect(store.unavailable == reason)
        #expect(!store.isSignedIn)
        #expect(store.keys.deviceID == keys.deviceID)
        #expect(fake.writes.isEmpty)
        #expect(fake.deletes.isEmpty)
    }

    @Test func refusedLoginKeychainPromptIsUnavailable() throws {
        let (fake, _) = try Self.signedIn()
        fake.set(Self.keysService, .abandoned)
        let store = makeStore(fake)
        #expect(store.unavailable == .loginKeychainPromptDenied)
        #expect(store.unavailable?.allowsStartOver == true)
        #expect(fake.writes.isEmpty)
        #expect(fake.deletes.isEmpty)
    }

    @Test func corruptIdentityIsNeverOverwritten() throws {
        let (fake, _) = try Self.signedIn()
        fake.set(Self.keysService, .found(Data(repeating: 7, count: 10)))
        let store = makeStore(fake)
        #expect(store.unavailable == .unreadableIdentity)
        #expect(fake.writes.isEmpty)
        #expect(fake.deletes.isEmpty)
        #expect(fake.load(service: Self.keysService, account: "default", allowOneTimePrompt: false) == .found(Data(repeating: 7, count: 10)))
    }

    /// While unavailable, sign-out, sign-in and the account calls never reach the keychain,
    /// the snapshot or the service.
    @Test func unavailableStoreRefusesWritesDeletesAndSignIn() async throws {
        let (fake, keys) = try Self.signedIn()
        try writeSnapshot(deviceID: keys.deviceID, name: "Ada")
        fake.set(Self.keysService, .failed(errSecInteractionNotAllowed))
        let store = makeStore(fake)
        store.signOutLocally()
        await store.verifyEmail(token: "token")
        await store.exchangeLoginCode("code")
        await store.signOut()
        await store.reload()
        #expect(store.unavailable == .locked(errSecInteractionNotAllowed))
        #expect(store.errorMessage == AccountUnavailableReason.locked(errSecInteractionNotAllowed).explanation)
        #expect(fake.writes.isEmpty)
        #expect(fake.deletes.isEmpty)
        #expect(snapshotExists)
        #expect(!store.startOver())
        #expect(fake.writes.isEmpty)
    }

    @Test func cachedProfileStaysVisibleWhileUnavailable() throws {
        let (fake, keys) = try Self.signedIn()
        try writeSnapshot(deviceID: keys.deviceID, name: "Ada Lovelace")
        fake.set(Self.keysService, .failed(errSecMissingEntitlement))
        let store = makeStore(fake)
        #expect(store.unavailable == .missingEntitlement)
        #expect(store.cachedProfile?.displayName == "Ada Lovelace")
        #expect(store.profile == nil)
    }

    // MARK: Recovery

    @Test func recoversSignedInWithoutWriting() async throws {
        let (fake, keys) = try Self.signedIn()
        try writeSnapshot(deviceID: keys.deviceID, name: "Ada")
        let stored = fake.load(service: Self.keysService, account: "default", allowOneTimePrompt: false)
        fake.set(Self.keysService, .failed(errSecInteractionNotAllowed))
        let store = makeStore(fake)
        #expect(store.unavailable != nil)

        // Still locked: stays unavailable.
        #expect(await store.retryUnavailable() == false)
        #expect(store.unavailable != nil)

        // Unlocked: the same identity and session come back.
        fake.set(Self.keysService, stored)
        #expect(await store.retryUnavailable())
        #expect(store.unavailable == nil)
        #expect(store.isSignedIn)
        #expect(store.keys.deviceID == keys.deviceID)
        #expect(store.session?.deviceID == keys.deviceID)
        #expect(store.profile?.displayName == "Ada")
        #expect(store.cachedProfile == nil)
        #expect(fake.writes.isEmpty)
        #expect(fake.deletes.isEmpty)
    }

    @Test func recoversFromSessionFailure() async throws {
        let (fake, keys) = try Self.signedIn()
        let session = fake.load(service: Self.sessionService, account: "default", allowOneTimePrompt: false)
        fake.set(Self.sessionService, .failed(errSecAuthFailed))
        let store = makeStore(fake)
        #expect(store.unavailable == .accessDenied(errSecAuthFailed))
        fake.set(Self.sessionService, session)
        #expect(await store.retryUnavailable())
        #expect(store.isSignedIn)
        #expect(store.session?.deviceID == keys.deviceID)
        #expect(fake.writes.isEmpty)
        #expect(fake.deletes.isEmpty)
    }

    @Test func startOverAfterUnreadableIdentityWritesOnlyNewKeys() throws {
        let (fake, keys) = try Self.signedIn()
        fake.set(Self.keysService, .found(Data(repeating: 1, count: 3)))
        let store = makeStore(fake)
        #expect(store.startOver())
        #expect(store.unavailable == nil)
        #expect(!store.isSignedIn)
        #expect(store.keys.deviceID != keys.deviceID)
        #expect(fake.writes == [Self.keysService])
        #expect(fake.deletes.isEmpty)
    }

    @Test func startOverAfterSessionPromptRefusedKeepsIdentity() throws {
        let (fake, keys) = try Self.signedIn()
        fake.set(Self.sessionService, .abandoned)
        let store = makeStore(fake)
        #expect(store.unavailable == .loginKeychainPromptDenied)
        #expect(store.startOver())
        #expect(store.unavailable == nil)
        #expect(!store.isSignedIn)
        #expect(store.keys.deviceID == keys.deviceID)
        #expect(fake.writes.isEmpty)
        #expect(fake.deletes.isEmpty)
    }

    @Test func ephemeralBuildIsReported() {
        let fake = FakeSecrets()
        fake.ephemeral = true
        #expect(makeStore(fake).isEphemeralBuild)
        #expect(!makeStore(FakeSecrets()).isEphemeralBuild)
    }
}
