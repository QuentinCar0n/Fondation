import SwiftUI

/// The open thread's page did not load (D11, chat reliability audit 2026-12-17): shown in place of
/// the skeleton (iPhone) or the empty timeline (Mac), with Retry. Retries go on behind it.
public struct ThreadLoadFailedView: View {
    let message: String
    let onRetry: () -> Void

    public init(message: String, onRetry: @escaping () -> Void) {
        self.message = message
        self.onRetry = onRetry
    }

    public var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.bubble")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Couldn't load this chat")
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(4)
            Button("Retry") { onRetry() }
                .fAccentProminentButton(glass: false)
                .accessibilityIdentifier("fd.thread.loadRetry")
        }
        .padding(24)
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.thread.loadFailed")
    }
}
