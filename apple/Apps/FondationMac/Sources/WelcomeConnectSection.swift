import FondationKit
import SwiftUI

/// Étape facultative "Fondation Connect" du guide, sous sa ligne : se connecter ici au
/// compte Fondation, puis dans l'app iPhone avec le même compte pour atteindre ce Mac de partout.
/// États : "Connecting to …" pendant le chargement, "… sign-in did not load. Check your connection,
/// then try again." + "Check …" quand le service ne répond pas, puis la connexion par code envoyé par e-mail.
struct WelcomeConnectSection: View {
    @Environment(\.colorScheme) private var scheme
    private enum Load: Equatable { case loading, unreachable, ready }
    @State private var load: Load = .loading
    @State private var account: AccountStore?
    @State private var email = ""
    @State private var code = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .task { await check() }
    }

    @ViewBuilder private var content: some View {
        switch load {
        case .loading:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Connecting to Fondation Connect").textFont(.style(.body)).foregroundStyle(OnbColor.strong(scheme))
            }
        case .unreachable:
            Text("Fondation Connect sign-in did not load. Check your connection, then try again.")
                .textFont(.style(.body)).foregroundStyle(OnbColor.strong(scheme))
                .fixedSize(horizontal: false, vertical: true)
            OnbButton("Check Fondation Connect", kind: .outline, size: .sm) { Task { await check() } }
        case .ready:
            if let account { signIn(account) }
        }
    }

    @ViewBuilder private func signIn(_ a: AccountStore) -> some View {
        if a.isSignedIn {
            Text(a.isApproved ? "Sign in to the iPhone app with the same account to reach this Mac."
                              : "Approve this Mac from a device already on your account.")
                .textFont(.style(.callout)).foregroundStyle(OnbColor.muted(scheme))
            if !a.isApproved {
                ApprovalCodeText(a.approvalCode).textFont(.style(.title3, weight: .semibold, design: .monospaced))
                    .foregroundStyle(OnbColor.strong(scheme))
            }
        } else {
            Text("Reach this Mac from anywhere. Use the same account in the iPhone app.")
                .textFont(.style(.body)).foregroundStyle(OnbColor.strong(scheme))
                .fixedSize(horizontal: false, vertical: true)
            if let pending = a.emailPendingAddress {
                Text("Enter the code sent to \(pending).").textFont(.style(.callout)).foregroundStyle(OnbColor.muted(scheme))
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
                Text(err).textFont(.style(.callout)).foregroundStyle(FStyle.stop).lineLimit(2)
            }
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
