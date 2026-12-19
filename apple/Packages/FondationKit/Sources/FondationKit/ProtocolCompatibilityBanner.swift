import SwiftUI

/// The "update the other device" bar, shown above the app while the daemon and this app cannot
/// work together (`ProtocolCompatibility`). Nothing otherwise. It stays until the versions match:
/// the shell refreshes on reconnect, which clears it.
public struct ProtocolCompatibilityBanner: View {
    let compatibility: ProtocolCompatibility

    public init(_ compatibility: ProtocolCompatibility) {
        self.compatibility = compatibility
    }

    public var body: some View {
        if let title = compatibility.title, let message = compatibility.message {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("protocol-compatibility-banner")
        }
    }
}

public extension View {
    /// Shows `ProtocolCompatibilityBanner` above this view while `store`'s daemon and this app
    /// speak incompatible protocols.
    func protocolCompatibilityBanner(_ store: FondationStoreViewModel) -> some View {
        safeAreaInset(edge: .top, spacing: 0) {
            ProtocolCompatibilityBanner(store.protocolCompatibility)
        }
    }
}
