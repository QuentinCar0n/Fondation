import SwiftUI
import AuthenticationServices
import CryptoKit
import FondationKit

// Connexion OpenRouter (T3 iOS OpenRouterSignIn.tsx) : « Sign in with OpenRouter » (OAuth PKCE public
// d'OpenRouter, sans enregistrement d'app : https://openrouter.ai/auth puis POST /api/v1/auth/keys avec le
// vérificateur), « Finish signing in on OpenRouter, then come back here. », messages d'échec, puis le séparateur
// « or paste an API key » au-dessus du champ de clé. La clé (obtenue ou collée) est gardée dans le trousseau de
// l'appareil (MSKeychain, jamais affichée ni journalisée) et enregistrée sur l'environnement qui transcrit.

enum MSOpenRouter {
    static let keychainAccount = "speech.openrouter"
    static let callbackScheme = "fondation"
    static let callbackURL = "fondation://openrouter-callback"

    static func verifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64url(Data(bytes))
    }

    static func challenge(_ verifier: String) -> String {
        base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func authorizationURL(challenge: String) -> URL? {
        var c = URLComponents(string: "https://openrouter.ai/auth")
        c?.queryItems = [.init(name: "callback_url", value: callbackURL), .init(name: "code_challenge", value: challenge),
                         .init(name: "code_challenge_method", value: "S256")]
        return c?.url
    }

    /// Échange le code contre une clé (aucun secret client).
    static func exchange(code: String, verifier: String) async -> String? {
        guard let url = URL(string: "https://openrouter.ai/api/v1/auth/keys") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["code": code, "code_verifier": verifier, "code_challenge_method": "S256"])
        guard let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return obj["key"] as? String
    }
}

struct MSOpenRouterSignIn: View {
    /// Reçoit la clé obtenue (trousseau déjà à jour).
    let onKey: (String) async -> Void
    @Environment(\.webAuthenticationSession) private var webAuth
    @State private var phase = "idle"   // idle, starting, waiting
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { Task { await start() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.branch").font(.system(size: 14))
                    Text(phase == "waiting" ? "Sign in again" : "Sign in with OpenRouter").font(.system(size: 15, weight: .semibold))
                }
                .frame(maxWidth: .infinity, minHeight: 40)
                .foregroundStyle(Color.black)
                .background(T3M.fg, in: RoundedRectangle(cornerRadius: MSMetrics.innerRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(phase == "starting")
            .accessibilityLabel(phase == "waiting" ? "Sign in again" : "Sign in with OpenRouter")
            if phase == "waiting" {
                Text("Finish signing in on OpenRouter, then come back here.").font(MSType.footnote).foregroundStyle(T3M.muted)
            }
            if !error.isEmpty {
                Text(error).font(MSType.footnote).foregroundStyle(T3M.danger).accessibilityAddTraits(.isStaticText)
            }
            HStack(spacing: 12) {
                Rectangle().fill(T3M.border).frame(height: 1)
                Text("or paste an API key").font(MSType.footnote).foregroundStyle(T3M.muted).fixedSize()
                Rectangle().fill(T3M.border).frame(height: 1)
            }
            .accessibilityElement(children: .combine)
        }
        .padding(MSMetrics.innerPad)
    }

    private func start() async {
        error = ""
        phase = "starting"
        let verifier = MSOpenRouter.verifier()
        guard let url = MSOpenRouter.authorizationURL(challenge: MSOpenRouter.challenge(verifier)) else {
            error = "Couldn’t start signing in with OpenRouter. Try again."; phase = "idle"; return
        }
        phase = "waiting"
        do {
            let callback = try await webAuth.authenticate(using: url, callbackURLScheme: MSOpenRouter.callbackScheme, preferredBrowserSession: .ephemeral)
            guard let code = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value else {
                error = "OpenRouter didn’t accept this sign-in. Sign in again."; phase = "idle"; return
            }
            guard let key = await MSOpenRouter.exchange(code: code, verifier: verifier) else {
                error = "Couldn’t reach OpenRouter. Try again."; phase = "idle"; return
            }
            MSKeychain.save(MSOpenRouter.keychainAccount, key)
            await onKey(key)
            phase = "idle"
        } catch {
            // Fenêtre fermée par l'utilisateur : retour à l'état initial, sans message.
            if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                self.error = "This OpenRouter sign-in expired. Sign in again."
            }
            phase = "idle"
        }
    }
}
