import SwiftUI
import AVFoundation
import Speech

// ── Email du compte provider, masqué par défaut (T3 « Toggle account email visibility ») ──

/// Lit l'email du compte connecté dans la config locale du CLI, hors du thread principal.
/// Claude : ~/.claude.json `oauthAccount.emailAddress`. Codex : `email` du JWT `tokens.id_token` de auth.json.
enum ProviderAccountEmail {
    nonisolated static func read(driverKind: String, codexHome: String?) async -> String? {
        await Task.detached(priority: .utility) { () -> String? in
            let home = NSHomeDirectory()
            switch driverKind {
            case "claude":
                guard let d = FileManager.default.contents(atPath: home + "/.claude.json"),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let acc = o["oauthAccount"] as? [String: Any] else { return nil }
                return acc["emailAddress"] as? String
            case "codex":
                let dir = codexHome.map { ($0 as NSString).expandingTildeInPath } ?? home + "/.codex"
                guard let d = FileManager.default.contents(atPath: dir + "/auth.json"),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let tokens = o["tokens"] as? [String: Any],
                      let jwt = tokens["id_token"] as? String else { return nil }
                let parts = jwt.split(separator: ".")
                guard parts.count > 1 else { return nil }
                var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                while b64.count % 4 != 0 { b64 += "=" }
                guard let pd = Data(base64Encoded: b64),
                      let claims = try? JSONSerialization.jsonObject(with: pd) as? [String: Any] else { return nil }
                return claims["email"] as? String
            default:
                return nil
            }
        }.value
    }

    /// Masque la partie locale : « j•••••@example.com ».
    static func masked(_ email: String) -> String {
        guard let at = email.firstIndex(of: "@") else { return String(repeating: "•", count: 8) }
        let local = email[..<at]
        return String(local.prefix(1)) + String(repeating: "•", count: max(3, local.count - 1)) + email[at...]
    }
}

/// Email masqué avec un bouton œil, comme le composant de révélation de T3.
struct AccountEmailToggle: View {
    let driverKind: String
    var codexHome: String? = nil
    @State private var email: String?
    @State private var revealed = false

    var body: some View {
        // HStack plutôt que Group : un `.task` posé sur une vue vide ne se lance jamais.
        HStack(spacing: 0) {
            Color.clear.frame(width: 0, height: 1)
            if let email {
                HStack(spacing: 4) {
                    Text(verbatim: revealed ? email : ProviderAccountEmail.masked(email))
                        .font(SFont.ui(12.5)).foregroundStyle(.secondary).lineLimit(1)
                    Button { revealed.toggle() } label: {
                        Image(systemName: revealed ? "eye.slash" : "eye").font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Toggle account email visibility")
                    .help(revealed ? "Click to hide email" : "Click to reveal email")
                }
            }
        }
        .task(id: driverKind) { email = await ProviderAccountEmail.read(driverKind: driverKind, codexHome: codexHome) }
    }
}
