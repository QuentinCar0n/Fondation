import AuthenticationServices
import CryptoKit
import Foundation
import Testing
@testable import FondationKit

/// Client half of the Sign in with Apple nonce contract. The account service
/// (services/account, `AppleVerifier.Verify`) accepts a token only when its `nonce` claim is the
/// lowercase hex SHA-256 of the raw nonce the app sends next to it.
@MainActor
@Suite struct AppleNonceTests {
    @Test func requestCarriesTheHashOfTheRawNonceSentToTheService() {
        let request = ASAuthorizationAppleIDProvider().createRequest()
        let raw = AccountAuthorization.prepare(request)
        let expected = SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(request.nonce == expected)
        #expect(expected.count == 64)
        #expect(Set(request.requestedScopes ?? []) == [.email, .fullName])
        // 32 random bytes, base64url without padding.
        #expect(raw.count == 43)
    }

    @Test func everyRequestGetsItsOwnNonce() {
        let a = AccountAuthorization.prepare(ASAuthorizationAppleIDProvider().createRequest())
        let b = AccountAuthorization.prepare(ASAuthorizationAppleIDProvider().createRequest())
        #expect(a != b)
    }
}
