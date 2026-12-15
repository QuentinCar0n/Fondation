import SwiftUI
import UIKit
import FondationKit

// T3 DatabaseStorageNotice.tsx (Settings > Maintenance, tous projets) : section « Reclaim database space »
// quand la base d'un environnement garde au moins 1 GiB de pages libres (shouldRecommendDatabaseCompaction),
// une ligne par environnement (libellé, commande de compactage, « <n> GiB », appui = copie de la commande),
// puis « Dismiss » qui masque la recommandation de ces environnements (dismissedDatabaseStorageNotices).
// Source côté démon : GET /api/database-storage (fondation-remote schedule_options.rs).

struct MSDatabaseStorageStatus: Decodable, Equatable {
    let databaseBytes: UInt64
    let reclaimableBytes: UInt64
    let incrementalVacuumEnabled: Bool
    let compactCommand: String
    let recommended: Bool
}

struct MSDatabaseStorageNotice: View {
    @Bindable var store: FondationStoreViewModel
    @State private var targets = MSSettingsTargets.shared
    @State private var rows: [(id: String, label: String, status: MSDatabaseStorageStatus)] = []
    @State private var copied: String?
    @AppStorage("fondation.mobile.dismissedDatabaseStorageNotices") private var dismissedRaw = ""

    private var dismissed: Set<String> { Set(dismissedRaw.split(separator: "\n").map(String.init)) }
    private var visible: [(id: String, label: String, status: MSDatabaseStorageStatus)] {
        rows.filter { !dismissed.contains($0.id) }
    }

    private static func gib(_ bytes: UInt64) -> String {
        "\((Double(bytes) / 1_073_741_824).formatted(.number.precision(.fractionLength(1)))) GiB"
    }

    var body: some View {
        let list = visible
        VStack(alignment: .leading, spacing: 0) {
            if list.isEmpty {
                // Vue vide de taille nulle : porte le .task (un Group vide ne déclenche pas le chargement).
                Color.clear.frame(height: 0)
            } else {
                MSSection("Reclaim database space",
                          footer: "Run the copied command on each machine.",
                          info: "These databases still hold space freed by history cleanup. Run the command on each machine to reclaim it. It restarts the background service. Quit the desktop app first if it hosts the environment.") {
                    ForEach(Array(list.enumerated()), id: \.element.id) { i, row in
                        MSActionRow(icon: "doc.on.doc", label: row.label, hint: row.status.compactCommand,
                                    value: Self.gib(row.status.reclaimableBytes), separated: i > 0, chevron: false) {
                            UIPasteboard.general.string = row.status.compactCommand
                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                            copied = row.id
                        }
                    }
                    MSActionRow(icon: "xmark", label: "Dismiss", separated: true, chevron: false) {
                        dismissedRaw = (dismissed.union(list.map(\.id))).sorted().joined(separator: "\n")
                    }
                }
            }
        }
        .task(id: "\(store.baseURL.absoluteString)|\(targets.remotes.map(\.id).joined(separator: ","))") { await load() }
    }

    private func load() async {
        var out: [(id: String, label: String, status: MSDatabaseStorageStatus)] = []
        var bases: [(String, String, URL)] = [(store.baseURL.absoluteString, msHostLabel(store), store.baseURL)]
        bases += targets.remotes.map { ($0.url.absoluteString, $0.label, $0.url) }
        for (id, label, url) in bases {
            guard let (d, r) = try? await URLSession.shared.data(from: url.appendingPathComponent("api/database-storage")),
                  (r as? HTTPURLResponse)?.statusCode == 200,
                  let s = try? JSONDecoder().decode(MSDatabaseStorageStatus.self, from: d), s.recommended else { continue }
            out.append((id, label, s))
        }
        // T3 trie par octets récupérables décroissants (state/server.ts databaseCompactionRecommendations).
        rows = out.sorted { $0.status.reclaimableBytes > $1.status.reclaimableBytes }
    }
}
