import FondationKit
import SwiftUI
import UIKit

/// Bannières système de T3 sous le composer (alert, ambre) : environnement hors ligne ou en reconnexion.
/// Libellés T3 : "<machine> is reconnecting", "T3 Code on <machine> did not answer", "Show details: …", "Retry now".
struct MobileReconnectBanner: View {
    @Environment(\.colorScheme) private var scheme
    let machine: String
    let detail: String
    let onRetry: () -> Void
    @State private var showDetails = false

    var body: some View {
        let amber = T3.hex(0xF59E0B)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: "wifi.slash").font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                Text("\(machine) is reconnecting")
                    .font(.system(size: 13))
                    .foregroundStyle(T3.fg(scheme))
                    .lineLimit(1)
                Button { showDetails.toggle() } label: {
                    Image(systemName: "info.circle").font(.system(size: 13)).foregroundStyle(T3.fgMuted(scheme))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show details: \(machine) is reconnecting")
                Spacer(minLength: 0)
            }
            if showDetails {
                Text("Fondation on \(machine) did not answer")
                    .font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                Text(detail).font(.system(size: 11, design: .monospaced)).foregroundStyle(T3.fgMuted(scheme)).lineLimit(3)
            }
            HStack {
                Spacer()
                Button("Retry now", action: onRetry)
                    .buttonStyle(.plain)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(T3.fg(scheme))
                    .padding(.horizontal, 8)
                    .frame(height: 28)
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(amber.opacity(0.16))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(amber.opacity(0.45), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(machine) is reconnecting")
    }
}

/// Bannière d'erreur T3 : message, "Copy request for admin", "Dismiss error".
struct MobileErrorBanner: View {
    @Environment(\.colorScheme) private var scheme
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        let red = T3.hex(0xF87171)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle").font(.system(size: 13)).foregroundStyle(red)
                .padding(.top, 7)
            Text(message).font(.system(size: 13)).foregroundStyle(T3.fg(scheme)).lineLimit(4)
                .padding(.vertical, 6)
            Spacer(minLength: 0)
            Button {
                UIPasteboard.general.string = "Fondation error: \(message)"
            } label: {
                Image(systemName: "doc.on.doc").font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Copy request for admin")
            Button(action: onDismiss) {
                T3Icon(name: .x, size: 12, color: T3.fgMuted(scheme)).frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss error")
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .background(red.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(red.opacity(0.3), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Error")
    }
}

/// Bannière info T3 `fresh-session` (après `/clear`) : "Your next message starts a fresh session",
/// "The agent won't see earlier messages in this thread.", fermeture "Keep the current session".
struct MobileFreshSessionBanner: View {
    @Environment(\.colorScheme) private var scheme
    let onKeep: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.clockwise").font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme)).padding(.top, 2)
            // T3 mobile (FreshSessionNotice) : un seul message.
            Text("Your next message starts a fresh session. The agent won't see earlier messages in this thread.")
                .font(.system(size: 13)).foregroundStyle(T3.fg(scheme))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: onKeep) {
                T3Icon(name: .x, size: 12, color: T3.fgMuted(scheme)).frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Keep the current session")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        .background(T3.pill(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// Carte T3 mobile `UsageLimitRecoveryCard` (bordure ambre) : "Usage limit reached. Resets <date>.",
/// liens Resume at reset / Cancel auto-resume / Resume now et Snooze until reset / Wake now.
struct MobileUsageLimitCard: View {
    @Environment(\.colorScheme) private var scheme
    var store: FondationStoreViewModel
    let thread: ThreadSummary
    @State private var error: String?

    var body: some View {
        let amber = T3M.warning
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let reset = thread.runState.resetAtMs
        let passed = reset.map { $0 <= now } ?? true
        let auto = thread.runState.autoResume == true && !passed
        let snoozed = (thread.snoozedUntilMs ?? 0) > now && !passed
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "gauge.with.dots.needle.100percent").font(.system(size: 13)).foregroundStyle(amber).padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(message(reset: reset, passed: passed, auto: auto))
                    .font(.system(size: 14)).foregroundStyle(amber)
                if reset != nil {
                    HStack(spacing: 16) {
                        link(auto ? "Cancel auto-resume" : passed ? "Resume now" : "Resume at reset") {
                            if passed && !auto {
                                await store.sendTurn(text: "Continue", threadId: thread.id)
                            } else if await !store.setAutoResume(threadId: thread.id, !auto) {
                                error = "Could not change limit recovery."
                            }
                        }
                        if let reset {
                            // [threads-B] T3 keeps the link, disabled once the reset passed; a late tap explains why.
                            link(snoozed ? "Wake now" : "Snooze until reset") {
                                if !snoozed, reset <= Int64(Date().timeIntervalSince1970 * 1000) {
                                    error = "The reset time has passed. Retry the thread manually."
                                    return
                                }
                                await store.snoozeThread(thread.id, until: snoozed ? nil : Date(timeIntervalSince1970: Double(reset) / 1000))
                            }
                            .disabled(!snoozed && passed)
                            .opacity(!snoozed && passed ? 0.5 : 1)
                        }
                    }
                    .frame(minHeight: 44)
                }
                if let error {
                    Text(error).font(.system(size: 14)).foregroundStyle(T3M.danger).accessibilityAddTraits(.isStaticText)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(T3M.screen, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(amber.opacity(0.25), lineWidth: 1))
    }

    private func message(reset: Int64?, passed: Bool, auto: Bool) -> String {
        guard let reset else {
            return "Usage limit reached. The provider did not report a reset time. Retry manually when your limit is available."
        }
        let date = Date(timeIntervalSince1970: Double(reset) / 1000)
            .formatted(.dateTime.month(.abbreviated).day().hour().minute())
        if auto { return "Usage limit reached. Resumes \(date)." }
        return passed ? "Usage limit reached. Reset \(date)." : "Usage limit reached. Resets \(date)."
    }

    private func link(_ label: String, action: @escaping () async -> Void) -> some View {
        Button { error = nil; Task { @MainActor in await action() } } label: {
            Text(label).font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.primary)
        }
        .buttonStyle(.plain)
    }
}
