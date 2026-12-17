import FondationKit
import SwiftUI

/// Étape "Fondation Connect" de l'onboarding (T3 /welcome, étape T3 Connect) : se connecter ici au
/// compte Fondation, puis dans l'app iPhone avec le même compte pour atteindre ce Mac de partout.
/// États T3 : "Connecting to …" pendant le chargement, "… sign-in did not load. Check your connection,
/// then try again." + "Check …" quand le service ne répond pas, puis la connexion par code envoyé par e-mail.
struct WelcomeConnectSection: View {
    @Environment(\.colorScheme) private var scheme
    private enum Load: Equatable { case loading, unreachable, ready }
    @State private var load: Load = .loading
    @State private var account: AccountStore?
    @State private var email = ""
    @State private var code = ""
    /// Left column title: "Account" (T3 welcome) or "1  Sign in" (simple welcome).
    var label = "Account"

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Text(label).font(.system(size: 14)).foregroundStyle(OnbColor.muted(scheme))
                .frame(height: 40, alignment: .center).offset(y: -1)
                .padding(.top, 16)
                .frame(width: 136, alignment: .topLeading)
            HStack(alignment: .top, spacing: 0) {
                Image(systemName: "person.crop.circle").font(.system(size: 13)).foregroundStyle(OnbColor.muted(scheme))
                    .frame(width: 32, height: 20, alignment: .leading)
                VStack(alignment: .leading, spacing: 6) {
                    content
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 26)
        }
        .task { await check() }
    }

    @ViewBuilder private var content: some View {
        switch load {
        case .loading:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Connecting to Fondation Connect").font(.system(size: 14)).foregroundStyle(OnbColor.strong(scheme))
            }
        case .unreachable:
            Text("Fondation Connect sign-in did not load. Check your connection, then try again.")
                .font(.system(size: 14)).foregroundStyle(OnbColor.strong(scheme))
                .fixedSize(horizontal: false, vertical: true)
            OnbButton("Check Fondation Connect", kind: .outline, size: .sm) { Task { await check() } }
        case .ready:
            if let account { signIn(account) }
        }
    }

    @ViewBuilder private func signIn(_ a: AccountStore) -> some View {
        if a.isSignedIn {
            Text(a.profile.map { "Signed in as \($0.email)" } ?? "Signed in to Fondation Connect")
                .font(.system(size: 14)).foregroundStyle(OnbColor.strong(scheme))
            Text(a.isApproved ? "Sign in to the iPhone app with the same account to reach this Mac."
                              : "Approve this Mac from a device already on your account, code \(a.approvalCode).")
                .font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
        } else {
            Text("Sign in to Fondation Connect here, then in the app with the same account.")
                .font(.system(size: 14)).foregroundStyle(OnbColor.strong(scheme))
                .fixedSize(horizontal: false, vertical: true)
            if let pending = a.emailPendingAddress {
                Text("Enter the code sent to \(pending).").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                HStack(spacing: 8) {
                    TextField("Sign-in code", text: $code).textFieldStyle(.roundedBorder).frame(width: 160)
                        .accessibilityLabel("Sign-in code")
                        .onSubmit { verify(a) }
                    OnbButton("Sign in", kind: .primary, size: .sm, busy: a.busy) { verify(a) }
                        .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty || a.busy)
                }
            } else {
                HStack(spacing: 8) {
                    TextField("Email", text: $email).textFieldStyle(.roundedBorder).frame(width: 240)
                        .textContentType(.emailAddress)
                        .accessibilityLabel("Email")
                        .onSubmit { send(a) }
                    OnbButton("Email me a code", kind: .outline, size: .sm, busy: a.busy) { send(a) }
                        .disabled(!email.contains("@") || a.busy)
                }
            }
            if let err = a.errorMessage {
                Text(err).font(.system(size: 12)).foregroundStyle(T3.stop).lineLimit(2)
            }
            Text("Optional. You can sign in later in Settings, Fondation Connect.")
                .font(.system(size: 11)).foregroundStyle(OnbColor.footer(scheme))
        }
    }

    private func send(_ a: AccountStore) {
        let e = email.trimmingCharacters(in: .whitespaces)
        guard e.contains("@") else { return }
        Task { await a.startEmail(e) }
    }

    private func verify(_ a: AccountStore) {
        let c = code.trimmingCharacters(in: .whitespaces)
        guard !c.isEmpty else { return }
        code = ""
        Task { await a.verifyEmail(code: c) }
    }

    /// Charge le compte (lecture du trousseau hors du fil principal) et vérifie que le service répond.
    private func check() async {
        load = .loading
        let a = await AccountStore.loadShared()
        account = a
        do {
            _ = try await a.api.providers()
            await a.reload()
            load = .ready
        } catch {
            load = .unreachable
        }
    }
}
