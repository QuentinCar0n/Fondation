import SwiftUI
import UIKit
import FondationKit

/// Settings > Diagnostics: "Share crash reports" (opt-in, off by default, sent to the Fondation
/// team through DiagnosticsSharing) and "Export diagnostics" (a redacted zip, DiagnosticsExport,
/// shared with the share sheet). Distinct from "Send crashes to your Mac" (MobileSettingsDiagnostics),
/// which only copies startup crashes to the user's own connected environment.
struct MobileDiagnosticsSharingSection: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage(DiagnosticsSharing.optInKey) private var share = false
    @State private var exporting = false
    @State private var exported: ExportedZip?
    @State private var exportError: String?

    struct ExportedZip: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    private var uploadAvailable: Bool { DiagnosticsSharing.uploadURL != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MSSection("Help improve Fondation",
                      footer: uploadAvailable
                        ? "Reports go to the Fondation team."
                        : "Not available in this build. Use Export diagnostics to share reports.",
                      info: uploadAvailable
                        ? "Off by default. Sends crash, hang and performance reports to the Fondation team, not to your Mac, without paths, names or credentials. Never your messages or files."
                        : nil) {
                MSSwitch(icon: "ladybug", label: "Share crash reports",
                         hint: "Sends anonymised crash, hang and performance reports from this device to the Fondation team. Separate from Send crashes to your Mac.",
                         isOn: Binding(get: { share }, set: { v in
                             share = v
                             if v { DiagnosticsSharing.uploadSoon() }
                         }),
                         disabled: !uploadAvailable)
                MSActionRow(icon: exporting ? "hourglass" : "doc.zipper",
                            label: exporting ? "Preparing…" : "Export diagnostics",
                            description: exportError,
                            hint: "Makes a zip of recent reports, the server's log tail and versions, redacted, and opens the share sheet.",
                            separated: true, disabled: exporting, chevron: false) {
                    Task { await export() }
                }
            }
        }
        .sheet(item: $exported) { zip in
            DiagnosticsShareSheet(items: [zip.url]).ignoresSafeArea()
        }
    }

    private func export() async {
        exporting = true
        exportError = nil
        defer { exporting = false }
        var attachments: [DiagnosticsExport.Attachment] = []
        if store.isConnected, let daemon = await DiagnosticsExport.daemonAttachment(baseURL: store.baseURL) {
            attachments.append(daemon)
        }
        do {
            exported = ExportedZip(url: try await DiagnosticsExport.makeZip(attachments: attachments))
            Haptics.success()
        } catch {
            exportError = "Could not write the diagnostics zip."
        }
    }
}

private struct DiagnosticsShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
