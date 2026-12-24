import FondationKit
import SwiftUI
import UIKit

/// Bannière d'erreur : message, "Copy request for admin", "Dismiss error".
struct MobileErrorBanner: View {
    @Environment(\.colorScheme) private var scheme
    let message: String
    /// Reloads what failed; shown as Try again when set.
    var onRetry: (() -> Void)? = nil
    let onDismiss: () -> Void

    var body: some View {
        let red = MStyle.danger
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle").glyphFont(13).foregroundStyle(red)
                .padding(.top, 7)
            Text(message).textFont(13).foregroundStyle(FStyle.fg(scheme)).lineLimit(4)
                .padding(.vertical, 6)
            Spacer(minLength: 0)
            Button {
                MobileCopy.copy("Fondation error: \(message)")
            } label: {
                Image(systemName: "doc.on.doc").glyphFont(12).foregroundStyle(FStyle.fgMuted(scheme))
                    .frame(width: 28, height: 28)
            }
            .iconTouch(28)
            .accessibilityLabel("Copy request for admin")
            if let onRetry {
                Button("Try again", action: onRetry)
                    .textFont(13, weight: .semibold)
                    .foregroundStyle(MStyle.primary)
                    .buttonStyle(.plain)
                    .frame(minHeight: 28)
                    .padding(.horizontal, 4)
            }
            Button(action: onDismiss) {
                FIcon(name: .x, size: 12, color: FStyle.fgMuted(scheme)).frame(width: 28, height: 28)
            }
            .iconTouch(28)
            .accessibilityLabel("Dismiss error")
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        // No clip: the buttons take the touch a little outside of the banner.
        .background(red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(red.opacity(0.3), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Error")
    }
}

/// Bannière info `fresh-session` (après `/clear`) : "Your next message starts a fresh session",
/// "The agent won't see earlier messages in this thread.", fermeture "Keep the current session".
struct MobileFreshSessionBanner: View {
    @Environment(\.colorScheme) private var scheme
    let onKeep: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.clockwise").glyphFont(12).foregroundStyle(FStyle.fgMuted(scheme)).padding(.top, 2)
            // Mobile (FreshSessionNotice) : un seul message.
            Text("Your next message starts a fresh session. The agent won't see earlier messages in this chat.")
                .textFont(13).foregroundStyle(FStyle.fg(scheme))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: onKeep) {
                FIcon(name: .x, size: 12, color: FStyle.fgMuted(scheme)).frame(width: 28, height: 28)
            }
            .iconTouch(28)
            .accessibilityLabel("Keep the current session")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        .background(FStyle.pill(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}
