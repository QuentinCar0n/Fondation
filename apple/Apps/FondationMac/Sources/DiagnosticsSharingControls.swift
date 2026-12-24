import SwiftUI
import FondationKit

/// Settings > Diagnostics > Crashes, top: "Share crash reports" (opt-in, off by default,
/// DiagnosticsSharing) and "Export diagnostics" (a redacted zip, DiagnosticsExport, shared with
/// the system share sheet or shown in Finder).
struct DiagnosticsSharingControls: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @AppStorage(DiagnosticsSharing.optInKey) private var share = false
    @State private var exporting = false
    @State private var exported: URL?
    @State private var exportError: String?

    private var uploadAvailable: Bool { DiagnosticsSharing.uploadURL != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Share crash reports").settingsFont(13, .medium).foregroundStyle(SettingsColors.strong(scheme))
                    SMuted(uploadAvailable
                           ? "Reports go to the Fondation team, never your messages or files."
                           : "Not available in this build: reports stay on this Mac. Use Export diagnostics to share them.")
                }
                Spacer()
                SSwitch(isOn: Binding(get: { share }, set: { v in
                    share = v
                    if v { DiagnosticsSharing.uploadSoon() }
                }), label: "Share crash reports")
                .disabled(!uploadAvailable)
            }
            .padding(10).sField()
            .pageInfoNote("Share crash reports", uploadAvailable
                          ? "Sends crash, hang and performance reports from this Mac to the Fondation team. Paths, names and anything that looks like a credential are removed. Never your messages or files."
                          : nil)

            HStack(spacing: 8) {
                SMuted("Read the zip before you share it.")
                Spacer()
                if let exported {
                    ShareLink(item: exported) { Label("Share", systemImage: "square.and.arrow.up") }
                        .controlSize(.regular)
                    SButton("Show in Finder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([exported])
                    }
                }
                SButton(exporting ? "Exporting…" : "Export diagnostics", systemImage: "doc.zipper") {
                    Task { await export() }
                }
                .disabled(exporting)
            }
            .pageInfoNote("Export diagnostics", "Makes a zip of recent reports, the server's log tail and versions, redacted. Read it before you share it.")
            if let exportError {
                Text(exportError).settingsFont(12).foregroundStyle(.red)
            }
        }
    }

    private func export() async {
        exporting = true
        exportError = nil
        defer { exporting = false }
        var attachments: [DiagnosticsExport.Attachment] = []
        if store.isConnected, let daemon = await DiagnosticsExport.daemonAttachment(baseURL: store.baseURL) {
            attachments.append(daemon)
        } else {
            // No answer from the server: the local logs of the daemon this app runs.
            let dir = DaemonSupervisor.appDataDirectory
            let tails = await Task.detached(priority: .userInitiated) { () -> [DiagnosticsExport.Attachment] in
                ["fondationd.log", "fondationd.err.log"].compactMap { name in
                    DiagnosticsExport.tail(of: dir.appendingPathComponent(name)).map { .init(name: name, text: $0) }
                }
            }.value
            attachments += tails
        }
        do {
            exported = try await DiagnosticsExport.makeZip(attachments: attachments)
        } catch {
            exportError = "Could not write the diagnostics zip (\(error.localizedDescription))."
        }
    }
}
