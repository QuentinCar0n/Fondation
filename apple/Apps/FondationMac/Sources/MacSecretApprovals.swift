import FondationKit
import SwiftUI

// #2, Settings > Connectors > Passwords on the Mac: the uses of a saved password that are always
// allowed, and the button of a source that is locked or keeps vaults to itself.

/// "Always allowed": what each requester may use without asking. Hidden when empty.
struct MacAlwaysAllowedSecrets: View {
    private let approvals = SecretApprovals.shared
    private let service = DeviceConnectorService.shared

    var body: some View {
        // The empty state still reads the list once: a section that is not drawn runs no task.
        VStack(alignment: .leading, spacing: 0) {
            if !approvals.always.isEmpty {
                SSection("Always allowed", accessory: {
                    if approvals.always.count > 1 {
                        SSmallButton("Remove all") { run { await approvals.revokeAll($0) } }
                    }
                }) {
                    ForEach(approvals.always) { grant in
                        SRow(grant.item, grant.line) {
                            SSmallButton("Remove") { run { await approvals.revoke(grant, $0) } }
                                .accessibilityLabel("Remove \(grant.item)")
                        }
                        .accessibilityIdentifier("fd.secrets.always.row")
                    }
                    if let error = approvals.error { SRow(error) }
                }
            }
        }
        .task { run { await approvals.refresh($0) } }
    }

    private func run(_ work: @escaping @MainActor (URL) async -> Void) {
        guard !HelperEventGuard.ignoresCurrentEvent(), let base = service.baseURL else { return }
        Task { await work(base) }
    }
}

/// "Unlock" on a locked source, "Open <manager>" on one that keeps vaults to itself (its own
/// sharing page decides which vaults Fondation sees). Nothing in any other state.
struct MacPasswordSourceAction: View {
    let source: PasswordSourceInfo
    private let service = DeviceConnectorService.shared
    @State private var unlocking = false

    var body: some View {
        if source.isLocked {
            SSmallButton("Unlock") { unlock() }.disabled(unlocking)
                .accessibilityLabel("Unlock \(source.title)")
        } else if source.hidesVaults, Self.path(source.id) != nil {
            SSmallButton("Open \(source.title)") { Self.open(source.id) }
        }
    }

    private func unlock() {
        // 1Password shows its own prompt when its command line tool is used; OnePass is unlocked in its app.
        guard source.id == "onepassword" else { return Self.open(source.id) }
        unlocking = true
        Task {
            _ = await service.testPasswordSource(source.id)
            unlocking = false
        }
    }

    static func path(_ id: String) -> String? {
        switch id {
        case "onepass": "/Applications/OnePass.app"
        case "onepassword": "/Applications/1Password.app"
        default: nil
        }
    }

    static func open(_ id: String) {
        if let path = path(id) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
    }
}
