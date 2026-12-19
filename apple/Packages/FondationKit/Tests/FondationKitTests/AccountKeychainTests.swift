import Foundation
import Security
import Testing
@testable import FondationKit

/// Where account secrets go per build (AccountKeychain). Never touches a real Keychain item:
/// the test process is not team-signed, so the user's slot ("default") stays in memory.
struct AccountKeychainTests {
    @Test func backendRule() {
        // Signed with the app identifier: data protection keychain, whatever the slot.
        #expect(AccountKeychain.chooseBackend(hasApplicationIdentifier: true, teamSigned: true, testSlot: false) == .dataProtection)
        #expect(AccountKeychain.chooseBackend(hasApplicationIdentifier: true, teamSigned: false, testSlot: true) == .dataProtection)
        // Team-signed without a profile (Developer ID release): legacy keychain, stable signature.
        #expect(AccountKeychain.chooseBackend(hasApplicationIdentifier: false, teamSigned: true, testSlot: false) == .legacy)
        // Ad-hoc build: only an explicit test slot reaches a keychain; the user's slot never does.
        #expect(AccountKeychain.chooseBackend(hasApplicationIdentifier: false, teamSigned: false, testSlot: true) == .legacy)
        #expect(AccountKeychain.chooseBackend(hasApplicationIdentifier: false, teamSigned: false, testSlot: false) == .memory)
    }

    #if os(macOS)
    @Test func unsignedProcessKeepsUserSlotInMemory() {
        #expect(!AccountKeychain.hasApplicationIdentifier)
        #expect(!AccountKeychain.isTeamSigned)
        #expect(AccountKeychain.backend(for: "default") == .memory)
        let service = "fondation.account.tests.\(UUID().uuidString)"
        #expect(AccountKeychain.load(service: service, account: "default") == .notFound)
        #expect(AccountKeychain.write(Data([1, 2, 3]), service: service, account: "default"))
        #expect(AccountKeychain.load(service: service, account: "default") == .found(Data([1, 2, 3])))
        #expect(AccountKeychain.status(service: service, account: "default") == errSecSuccess)
        AccountKeychain.delete(service: service, account: "default")
        #expect(AccountKeychain.status(service: service, account: "default") == errSecItemNotFound)
    }
    #endif
}
