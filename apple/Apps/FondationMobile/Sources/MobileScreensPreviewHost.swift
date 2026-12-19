import FondationKit
import SwiftUI
import UIKit

/// [ios-screens] T3 `hostSetup` (PreviewStreamWebView.tsx 636-660) : le démon vérifie le navigateur
/// d'aperçu de l'hôte (GET /api/preview-host, crates/fondation-remote/src/preview_host.rs) et renvoie la
/// commande à lancer une fois sur l'hôte. L'app affiche l'état et une ligne « Copy <commande> ».
/// Rien n'est installé automatiquement.
struct MobileScreensPreviewHost: Decodable, Equatable {
    let ready: Bool
    let need: String?
    let command: String?
    let message: String?

    /// nil si le démon ne connaît pas la route (ancien démon) ou ne répond pas : l'aperçu continue.
    static func fetch(_ base: URL) async -> MobileScreensPreviewHost? {
        guard let (d, r) = try? await DaemonClient.shared.data(from: base.appendingPathComponent("api/preview-host")),
              (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(MobileScreensPreviewHost.self, from: d)
    }
}

/// Ligne monospace sélectionnable + « Copy », comme T3 (bordure secondaire, pleine largeur).
struct MobileScreensHostSetupRow: View {
    let command: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = command
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
        } label: {
            HStack(spacing: 8) {
                Text(command).font(.scaled(14, design: .monospaced)).foregroundStyle(T3M.fg)
                    .multilineTextAlignment(.leading).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(copied ? "Copied" : "Copy").font(.scaled(12)).foregroundStyle(T3M.muted)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(T3M.mutedDecor.opacity(0.25)))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Copy \(command)")
        .accessibilityValue(copied ? "Copied" : "")
        .accessibilityAddTraits(.isButton)
    }
}
