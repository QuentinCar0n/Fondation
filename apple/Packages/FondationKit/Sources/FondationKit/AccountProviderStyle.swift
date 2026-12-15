import AuthenticationServices
import SwiftUI

/// How a sign-in method is named and drawn in every account screen (Mac and iOS). Real brand
/// marks only: the Apple logo and the passkey and envelope SF Symbols, and the official GitHub
/// mark, a vector asset named `GitHubMark` in each app's asset catalog (Primer Octicons, MIT).
public enum AccountProviderStyle {
    /// Asset catalog name of the GitHub mark (template rendering, follows the text color).
    public static let githubAsset = "GitHubMark"

    public static func name(_ provider: String) -> String {
        switch provider {
        case "email": "E-mail"
        case "apple": "Apple"
        case "github": "GitHub"
        case "passkey": "Passkey"
        default: provider.capitalized
        }
    }

    /// SF Symbol of the method, or nil when its mark is an asset (GitHub).
    public static func systemImage(_ provider: String) -> String? {
        switch provider {
        case "apple": "apple.logo"
        case "passkey": "person.badge.key"
        case "github": nil
        default: "envelope"
        }
    }

    /// One string for icon helpers that take "asset:<name>" or an SF Symbol name.
    public static func iconToken(_ provider: String) -> String {
        systemImage(provider) ?? "asset:\(githubAsset)"
    }

    /// True for an Apple "Hide My Email" relay address.
    public static func isPrivateRelay(_ email: String) -> Bool {
        email.lowercased().hasSuffix("@privaterelay.appleid.com")
    }

    /// What a method row shows after its name. The e-mail method repeats the account address
    /// already in the header, so it shows nothing then; Apple and GitHub always show which
    /// Apple ID or GitHub account is connected.
    public static func detail(_ identity: AccountIdentity, accountEmail: String) -> String? {
        let email = identity.email ?? ""
        let label = identity.label.isEmpty ? email : identity.label
        switch identity.provider {
        case "apple":
            // The label is "Apple ID" when Apple sent no verified address.
            return email.isEmpty ? (label.isEmpty ? nil : label) : email
        case "email":
            if label.isEmpty || label.caseInsensitiveCompare(accountEmail) == .orderedSame { return nil }
            return label
        default:
            return label.isEmpty ? nil : label
        }
    }

    /// Second line under an Apple row with a relay address, so the odd address is explained.
    public static func note(_ identity: AccountIdentity) -> String? {
        guard identity.provider == "apple", let e = identity.email, isPrivateRelay(e) else { return nil }
        return "Hide My Email address"
    }

    public static func isLinked(_ provider: String, in profile: AccountProfile?) -> Bool {
        profile?.identities.contains { $0.provider == provider } ?? false
    }
}

/// The mark of a sign-in method at a given size, in the current foreground color.
public struct AccountProviderIcon: View {
    let provider: String
    let size: CGFloat

    public init(_ provider: String, size: CGFloat = 16) {
        self.provider = provider
        self.size = size
    }

    public var body: some View {
        Group {
            if let symbol = AccountProviderStyle.systemImage(provider) {
                Image(systemName: symbol).font(.system(size: size * 0.9))
            } else {
                Image(AccountProviderStyle.githubAsset, bundle: .main)
                    .renderingMode(.template).resizable().scaledToFit()
                    .frame(width: size * 0.9, height: size * 0.9)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The system Sign in with Apple button (Apple's own mark and wording, HIG), black in light
/// mode and white in dark mode. `onResult` receives the token to send to the service; a cancel
/// arrives as an `ASAuthorizationError.canceled` failure.
public struct AccountAppleSignInButton: View {
    @Environment(\.colorScheme) private var scheme
    @State private var rawNonce = ""
    let label: SignInWithAppleButton.Label
    let onResult: @MainActor (Result<AccountAuthorization.AppleResult, Error>) -> Void

    public init(_ label: SignInWithAppleButton.Label = .signIn, onResult: @escaping @MainActor (Result<AccountAuthorization.AppleResult, Error>) -> Void) {
        self.label = label
        self.onResult = onResult
    }

    public var body: some View {
        SignInWithAppleButton(label) { request in
            rawNonce = AccountAuthorization.prepare(request)
        } onCompletion: { result in
            switch result {
            case .success(let auth): onResult(Result { try AccountAuthorization.appleResult(auth, rawNonce: rawNonce) })
            case .failure(let error): onResult(.failure(error))
            }
        }
        .signInWithAppleButtonStyle(scheme == .dark ? .white : .black)
        // The style is read once: a new button follows a change of appearance.
        .id(scheme)
        .accessibilityIdentifier("account.signInWithApple")
    }
}
