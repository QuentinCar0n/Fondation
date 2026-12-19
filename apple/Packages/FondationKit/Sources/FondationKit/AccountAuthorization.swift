import AuthenticationServices
import CryptoKit
import Foundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Sign in with Apple and passkey assertions through AuthenticationServices, shaped for the
/// account service. One request at a time; the system sheet is the only UI.
@MainActor
public final class AccountAuthorization: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding, ASWebAuthenticationPresentationContextProviding {
    private var continuation: CheckedContinuation<ASAuthorization, Error>?
    private var controller: ASAuthorizationController?

    public override init() {}

    public struct AppleResult: Sendable {
        public var identityToken: String
        public var rawNonce: String
        public var fullName: String
    }

    /// Runs Sign in with Apple. The request carries SHA-256(raw nonce) in hex; the service
    /// recomputes it from the raw nonce, so a stolen identity token cannot be replayed.
    public func signInWithApple() async throws -> AppleResult {
        let request = ASAuthorizationAppleIDProvider().createRequest()
        let raw = Self.prepare(request)
        let auth = try await perform([request])
        return try Self.appleResult(auth, rawNonce: raw)
    }

    /// Fills an Apple ID request (e-mail and name scopes, hashed nonce) and returns the raw
    /// nonce to send to the service. Also used by the system SignInWithAppleButton.
    public nonisolated static func prepare(_ request: ASAuthorizationAppleIDRequest) -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let raw = AccountB64.encode(Data(bytes))
        request.requestedScopes = [.email, .fullName]
        request.nonce = SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
        return raw
    }

    /// The identity token and name of a finished Apple authorization.
    public nonisolated static func appleResult(_ auth: ASAuthorization, rawNonce: String) throws -> AppleResult {
        guard let cred = auth.credential as? ASAuthorizationAppleIDCredential,
              let tokenData = cred.identityToken, let token = String(data: tokenData, encoding: .utf8) else {
            throw AccountAPIError(status: 0, code: "apple", message: "Sign in with Apple did not finish.")
        }
        let name = [cred.fullName?.givenName, cred.fullName?.familyName].compactMap { $0 }.joined(separator: " ")
        return AppleResult(identityToken: token, rawNonce: rawNonce, fullName: name)
    }

    /// What to show when Apple's sheet ends without a credential; nil when the person canceled.
    public nonisolated static func appleErrorMessage(_ error: Error) -> String? {
        if let e = error as? AccountAPIError { return e.message }
        guard let e = error as? ASAuthorizationError else { return "Sign in with Apple did not finish." }
        switch e.code {
        case .canceled: return nil
        case .unknown, .notHandled:
            // 1000 is what a build without the Sign in with Apple entitlement, or a device
            // without an Apple Account, gets back.
            return "Sign in with Apple is not available here. Check that this device is signed in to an Apple Account and that Fondation is a signed build."
        default: return "Sign in with Apple did not finish."
        }
    }

    /// Asserts a discoverable passkey for the options the service returned.
    public func assertPasskey(options: [String: Any]) async throws -> [String: Any] {
        let pk = options["publicKey"] as? [String: Any] ?? options
        guard let rpID = pk["rpId"] as? String,
              let challenge = (pk["challenge"] as? String).flatMap(AccountB64.decode) else {
            throw AccountAPIError(status: 0, code: "passkey", message: "Passkeys are not available yet.")
        }
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpID)
        let request = provider.createCredentialAssertionRequest(challenge: challenge)
        request.userVerificationPreference = .required
        let auth = try await perform([request])
        guard let a = auth.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion else {
            throw AccountAPIError(status: 0, code: "passkey", message: "The passkey sign-in did not finish.")
        }
        let id = AccountB64.encode(a.credentialID)
        var response: [String: Any] = [
            "clientDataJSON": AccountB64.encode(a.rawClientDataJSON),
            "authenticatorData": AccountB64.encode(a.rawAuthenticatorData),
            "signature": AccountB64.encode(a.signature),
        ]
        if let user = a.userID { response["userHandle"] = AccountB64.encode(user) }
        return ["id": id, "rawId": id, "type": "public-key", "response": response]
    }

    /// Registers a new passkey on the signed-in account.
    public func registerPasskey(options: [String: Any]) async throws -> [String: Any] {
        let pk = options["publicKey"] as? [String: Any] ?? options
        guard let rp = pk["rp"] as? [String: Any], let rpID = rp["id"] as? String,
              let user = pk["user"] as? [String: Any], let name = user["name"] as? String,
              let userID = (user["id"] as? String).flatMap(AccountB64.decode),
              let challenge = (pk["challenge"] as? String).flatMap(AccountB64.decode) else {
            throw AccountAPIError(status: 0, code: "passkey", message: "Passkeys are not available yet.")
        }
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpID)
        let request = provider.createCredentialRegistrationRequest(challenge: challenge, name: name, userID: userID)
        request.userVerificationPreference = .required
        let auth = try await perform([request])
        guard let r = auth.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration,
              let attestation = r.rawAttestationObject else {
            throw AccountAPIError(status: 0, code: "passkey", message: "The passkey was not saved.")
        }
        let id = AccountB64.encode(r.credentialID)
        return ["id": id, "rawId": id, "type": "public-key", "response": [
            "clientDataJSON": AccountB64.encode(r.rawClientDataJSON),
            "attestationObject": AccountB64.encode(attestation),
        ]]
    }

    private var webSession: ASWebAuthenticationSession?

    /// GitHub through the system web sheet; the service redirects to `fondation://auth/github`,
    /// which the sheet captures without the app registering the scheme.
    public func webSignIn(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            let s = ASWebAuthenticationSession(url: url, callback: .customScheme("fondation")) { callback, error in
                if let callback { cont.resume(returning: callback) } else {
                    cont.resume(throwing: error ?? AccountAPIError(status: 0, code: "github", message: "GitHub sign-in did not finish."))
                }
            }
            s.presentationContextProvider = self
            s.prefersEphemeralWebBrowserSession = false
            webSession = s
            s.start()
        }
    }

    private func perform(_ requests: [ASAuthorizationRequest]) async throws -> ASAuthorization {
        try await withCheckedThrowingContinuation { cont in
            continuation = cont
            let c = ASAuthorizationController(authorizationRequests: requests)
            c.delegate = self
            c.presentationContextProvider = self
            controller = c
            c.performRequests()
        }
    }

    public nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        let auth = authorization
        MainActor.assumeIsolated {
            continuation?.resume(returning: auth)
            continuation = nil
        }
    }

    public nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        MainActor.assumeIsolated {
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }

    public nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { Self.anchor() }
    }

    public nonisolated func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        MainActor.assumeIsolated { Self.anchor() }
    }

    static func anchor() -> ASPresentationAnchor {
        do {
            #if os(iOS)
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? ASPresentationAnchor()
            #else
            return NSApplication.shared.keyWindow ?? ASPresentationAnchor()
            #endif
        }
    }
}
