import FondationKit
import SwiftUI

// #2, Settings > Connectors > Passwords on iPhone and iPad: the uses of a saved password that are
// always allowed. The managers run on the Mac, so their own buttons are there.

/// "Always allowed": what each requester may use without asking. Hidden when empty.
struct MobileAlwaysAllowedSecrets: View {
    private let approvals = SecretApprovals.shared
    private let service = DeviceConnectorService.shared

    var body: some View {
        // The empty state still reads the list once: a section that is not drawn runs no task.
        VStack(alignment: .leading, spacing: 0) {
            if !approvals.always.isEmpty {
                MSSection("Always allowed") {
                    ForEach(Array(approvals.always.enumerated()), id: \.element.id) { i, grant in
                        if i > 0 { MSSeparator() }
                        MSRowLayout(label: grant.item, description: grant.line) {
                            Button("Remove") { run { await approvals.revoke(grant, $0) } }
                                .textFont(MSType.body)
                                .buttonStyle(.borderless)
                                .frame(minHeight: 44)
                                .accessibilityLabel("Remove \(grant.item)")
                        }
                        .accessibilityIdentifier("fd.secrets.always.row")
                    }
                    if approvals.always.count > 1 {
                        MSActionRow(label: "Remove all", separated: true, danger: true, chevron: false) {
                            run { await approvals.revokeAll($0) }
                        }
                    }
                }
                if let error = approvals.error { MSNote(error).foregroundStyle(MStyle.danger) }
            }
        }
        .task { run { await approvals.refresh($0) } }
    }

    private func run(_ work: @escaping @MainActor (URL) async -> Void) {
        guard let base = service.baseURL else { return }
        Task { await work(base) }
    }
}
