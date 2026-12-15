import AuthenticationServices
import XCTest
@testable import FondationKit

final class AccountProviderStyleTests: XCTestCase {
    private func identity(_ provider: String, label: String, email: String?) -> AccountIdentity {
        AccountIdentity(id: "i", provider: provider, label: label, email: email, createdAt: Date(), lastUsedAt: nil)
    }

    func testMarksAreRealBrandMarks() {
        XCTAssertEqual(AccountProviderStyle.systemImage("apple"), "apple.logo")
        XCTAssertEqual(AccountProviderStyle.systemImage("passkey"), "person.badge.key")
        XCTAssertEqual(AccountProviderStyle.systemImage("email"), "envelope")
        XCTAssertNil(AccountProviderStyle.systemImage("github"))
        XCTAssertEqual(AccountProviderStyle.iconToken("github"), "asset:GitHubMark")
        XCTAssertEqual(AccountProviderStyle.name("github"), "GitHub")
        XCTAssertEqual(AccountProviderStyle.name("email"), "E-mail")
    }

    func testAppleRowAlwaysShowsItsAddress() {
        // Same address as the account: still shown on the Apple row, so the link is visible.
        let same = identity("apple", label: "person@example.test", email: "person@example.test")
        XCTAssertEqual(AccountProviderStyle.detail(same, accountEmail: "person@example.test"), "person@example.test")
        let relay = identity("apple", label: "x1@privaterelay.appleid.com", email: "x1@privaterelay.appleid.com")
        XCTAssertEqual(AccountProviderStyle.detail(relay, accountEmail: "person@example.test"), "x1@privaterelay.appleid.com")
        XCTAssertEqual(AccountProviderStyle.note(relay), "Hide My Email address")
        XCTAssertNil(AccountProviderStyle.note(same))
        let none = identity("apple", label: "Apple ID", email: nil)
        XCTAssertEqual(AccountProviderStyle.detail(none, accountEmail: "person@example.test"), "Apple ID")
    }

    func testEmailRowDoesNotRepeatTheHeaderAddress() {
        let e = identity("email", label: "Person@Example.test", email: "person@example.test")
        XCTAssertNil(AccountProviderStyle.detail(e, accountEmail: "person@example.test"))
        XCTAssertEqual(AccountProviderStyle.detail(e, accountEmail: "other@example.test"), "Person@Example.test")
    }

    func testAppleCancelIsSilent() {
        XCTAssertNil(AccountAuthorization.appleErrorMessage(ASAuthorizationError(.canceled)))
        XCTAssertNotNil(AccountAuthorization.appleErrorMessage(ASAuthorizationError(.unknown)))
    }
}
