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

    /// A legacy item another signature owns (reinstall from Apple Development to Developer ID)
    /// is never written over: the write goes to this build's own slot, or is refused.
    @Test func foreignLegacyItemIsNeverOverwritten() {
        let foreign = AccountKeychain.Lookup.failed(errSecAuthFailed)
        #expect(AccountKeychain.Legacy.writeSlot(ownExists: false, ownAvailable: true, plain: foreign) == .own)
        #expect(AccountKeychain.Legacy.writeSlot(ownExists: false, ownAvailable: false, plain: foreign) == .none)
        #expect(AccountKeychain.Legacy.writeSlot(ownExists: false, ownAvailable: true,
                                                 plain: .failed(errSecInteractionNotAllowed)) == .own)
        // Ours or absent: the plain slot, as every released build always did.
        #expect(AccountKeychain.Legacy.writeSlot(ownExists: false, ownAvailable: true, plain: .found(Data([1]))) == .plain)
        #expect(AccountKeychain.Legacy.writeSlot(ownExists: false, ownAvailable: true, plain: .notFound) == .plain)
        // Once this build has its own slot, it keeps writing there.
        #expect(AccountKeychain.Legacy.writeSlot(ownExists: true, ownAvailable: true, plain: .notFound) == .own)
    }

    /// The one-time prompt marker left by a differently signed build counts as spent, so the
    /// account offers Start over instead of a dead "try again".
    @Test func foreignPromptMarkerCountsAsSpent() {
        #expect(AccountKeychain.markerState(.failed(errSecAuthFailed)) == .spent)
        #expect(AccountKeychain.markerState(.failed(errSecInteractionNotAllowed)) == .spent)
        #expect(AccountKeychain.markerState(.found(Data("1".utf8))) == .spent)
        #expect(AccountKeychain.markerState(.abandoned) == .spent)
        #expect(AccountKeychain.markerState(.notFound) == .unused)
        #expect(AccountKeychain.markerState(.failed(errSecNotAvailable)) == .unreadable)
    }

    @Test func ownSlotIsTaggedAndStable() {
        guard let tag = AccountKeychain.Legacy.ownTag else { return }
        #expect(tag.count == 12)
        #expect(AccountKeychain.Legacy.ownAccount("default") == "default#\(tag)")
        #expect(AccountKeychain.Legacy.ownAccount("default") == AccountKeychain.Legacy.ownAccount("default"))
    }
    #endif
}
