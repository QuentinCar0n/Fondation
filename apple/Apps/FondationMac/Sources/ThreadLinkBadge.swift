import FondationKit
import SwiftUI

/// T3 ChatHeader : badge "From <environnement>" après le titre d'un thread démarré par un agent
/// à travers un environnement lié (bulle : "Started by an agent on <env> through a linked environment.").
struct ThreadLinkBadge: View {
    let origin: String

    /// Libellé d'environnement tiré de `link_origin` : "linked:<env>" (thread lancé par l'agent d'un
    /// environnement lié) ou "mcp_launch" (lancé par un agent via le serveur MCP). Les autres origines
    /// (fork, delegate, schedule:…) ont déjà leur crumb parent ou leur ligne et n'ont pas de badge.
    static func label(for linkOrigin: String?) -> String? {
        guard let o = linkOrigin, !o.isEmpty else { return nil }
        if o.hasPrefix("linked:") { let l = String(o.dropFirst(7)); return l.isEmpty ? nil : l }
        if o == "mcp_launch" { return "MCP" }
        return nil
    }
    @Environment(\.colorScheme) private var scheme

    // Linked-environment badges are advanced (PLAN 2.3).
    var body: some View { badge.advancedOnly() }

    private var badge: some View {
        Text("From \(origin)")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(FondationPalette.workingBlue)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(FondationPalette.workingBlue.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .padding(.leading, 8)
            .help("Started by an agent on \(origin) through a linked environment.")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("From \(origin)")
    }
}
