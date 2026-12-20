import SwiftUI
import FondationKit

/// Ligne « Account » d'un fournisseur : le compte connecté en clair (adresse complète, retour à la
/// ligne au lieu d'une coupure, infobulle, sélectionnable), son œil de masquage mémorisé par driver,
/// puis les actions selon l'état : « Sign in » tant que personne n'est connecté, « Change account » et
/// « Sign out » ensuite, jamais les deux à la fois. Les boutons passent sous le compte quand la
/// place manque.
struct ProviderAccountRow: View {
    @Environment(\.colorScheme) private var scheme
    let provider: ProviderInstanceStatus
    let binary: String
    let environmentName: String

    @State private var email: String?
    @State private var emailLoaded = false
    @AppStorage private var revealed: Bool
    @State private var method: String

    init(provider: ProviderInstanceStatus, binary: String, environmentName: String) {
        self.provider = provider
        self.binary = binary
        self.environmentName = environmentName
        _revealed = AppStorage(wrappedValue: false, "providerAccountRevealed.\(provider.driverKind)")
        _method = State(initialValue: UserDefaults.standard.string(forKey: Pref.providerSignIn(provider.instanceId))
            ?? ProviderRecipes.signInMethods(provider.driverKind, binary: binary)[0].0)
    }

    /// Connecté : une adresse est lue, ou le fournisseur liste ses modèles sans rien demander.
    private var signedIn: Bool {
        if email != nil { return true }
        guard provider.available, provider.authRequired == nil else { return false }
        if ["signin", "unresponsive"].contains(provider.modelSource ?? "") { return false }
        return !provider.models.isEmpty
    }

    private var statusText: String {
        if let email { return revealed ? email : ProviderAccountEmail.masked(email) }
        if signedIn { return "Signed in on \(environmentName)." }
        if !emailLoaded { return " " }
        return "Not signed in on \(environmentName)."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                SText(text: "Account", size: 14, weight: .medium, lineHeight: 20).foregroundStyle(SettingsColors.strong(scheme))
                Circle().fill(signedIn ? FStyle.hex(0x00C950) : SettingsColors.muted(scheme).opacity(0.6)).frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(verbatim: statusText)
                    .font(SFont.ui(13))
                    .foregroundStyle(email != nil ? SettingsColors.strong(scheme) : SettingsColors.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .help(email ?? statusText)
                    .accessibilityLabel(email == nil ? statusText : (revealed ? "Signed in as \(email!)" : "Signed in, email hidden"))
                if email != nil {
                    Button { revealed.toggle() } label: {
                        Image(systemName: revealed ? "eye.slash" : "eye").font(.system(size: 12))
                            .frame(width: 20, height: 20).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(SettingsColors.muted(scheme))
                    .help(revealed ? "Hide email" : "Show email")
                    .accessibilityLabel(revealed ? "Hide account email" : "Show account email")
                }
                Spacer(minLength: 0)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { actions }
                VStack(alignment: .leading, spacing: 8) { actions }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: provider.driverKind) {
            email = await ProviderAccountEmail.read(driverKind: provider.driverKind, codexHome: nil)
            emailLoaded = true
        }
    }

    @ViewBuilder private var actions: some View {
        let methods = ProviderRecipes.signInMethods(provider.driverKind, binary: binary)
        let cmd = ProviderRecipes.signIn(provider.driverKind, binary: binary, method: method)
        let out = ProviderRecipes.signOut(provider.driverKind, binary: binary)
        if methods.count > 1 && !signedIn {
            SPicker(value: Binding(get: { method }, set: { method = $0; UserDefaults.standard.set($0, forKey: Pref.providerSignIn(provider.instanceId)) }),
                    options: methods, width: 180, label: "Sign-in method")
        }
        if let cmd {
            if signedIn {
                if let out {
                    SConfirmButton(title: "Change account", confirmTitle: "Change the \(provider.label) account?",
                                   message: "Opens Terminal and runs:\n\n\(out) && \(cmd)", confirmLabel: "Open Terminal") { SettingsShell.runInTerminal("\(out) && \(cmd)") }
                    SConfirmButton(title: "Sign out", confirmTitle: "Sign out of \(provider.label)?",
                                   message: "Opens Terminal and runs:\n\n\(out)", confirmLabel: "Sign out") { SettingsShell.runInTerminal(out) }
                }
            } else {
                SConfirmButton(title: "Sign in", prominent: true, confirmTitle: "Sign in to \(provider.label)?",
                               message: "Opens Terminal and runs:\n\n\(cmd)", confirmLabel: "Open Terminal") { SettingsShell.runInTerminal(cmd) }
            }
            SSmallButton("Copy sign-in command", icon: "copy") { SettingsShell.copy(cmd) }
                .help(cmd)
        }
    }
}
