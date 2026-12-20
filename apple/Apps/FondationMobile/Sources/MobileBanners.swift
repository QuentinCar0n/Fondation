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
            Image(systemName: "exclamationmark.circle").font(.scaled(13)).foregroundStyle(red)
                .padding(.top, 7)
            Text(message).font(.scaled(13)).foregroundStyle(FStyle.fg(scheme)).lineLimit(4)
                .padding(.vertical, 6)
            Spacer(minLength: 0)
            Button {
                MobileCopy.copy("Fondation error: \(message)")
            } label: {
                Image(systemName: "doc.on.doc").font(.scaled(12)).foregroundStyle(FStyle.fgMuted(scheme))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Copy request for admin")
            if let onRetry {
                Button("Try again", action: onRetry)
                    .font(.scaled(13, weight: .semibold))
                    .foregroundStyle(MStyle.primary)
                    .buttonStyle(.plain)
                    .frame(minHeight: 28)
                    .padding(.horizontal, 4)
            }
            Button(action: onDismiss) {
                FIcon(name: .x, size: 12, color: FStyle.fgMuted(scheme)).frame(width: 28, height: 28)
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

/// Bannière info `fresh-session` (après `/clear`) : "Your next message starts a fresh session",
/// "The agent won't see earlier messages in this thread.", fermeture "Keep the current session".
struct MobileFreshSessionBanner: View {
    @Environment(\.colorScheme) private var scheme
    let onKeep: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.clockwise").font(.scaled(12)).foregroundStyle(FStyle.fgMuted(scheme)).padding(.top, 2)
            // Mobile (FreshSessionNotice) : un seul message.
            Text("Your next message starts a fresh session. The agent won't see earlier messages in this thread.")
                .font(.scaled(13)).foregroundStyle(FStyle.fg(scheme))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: onKeep) {
                FIcon(name: .x, size: 12, color: FStyle.fgMuted(scheme)).frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Keep the current session")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        .background(FStyle.pill(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// Carte `UsageLimitRecoveryCard` (bordure ambre) : "Usage limit reached. Resets <date>.",
/// liens Resume at reset / Cancel auto-resume / Resume now et Snooze until reset / Wake now.
struct MobileUsageLimitCard: View {
    @Environment(\.colorScheme) private var scheme
    var store: FondationStoreViewModel
    let thread: ThreadSummary
    @State private var error: String?

    var body: some View {
        let amber = MStyle.warning
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let reset = thread.runState.resetAtMs
        let passed = reset.map { $0 <= now } ?? true
        let auto = thread.runState.autoResume == true && !passed
        let snoozed = (thread.snoozedUntilMs ?? 0) > now && !passed
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "gauge.with.dots.needle.100percent").font(.scaled(13)).foregroundStyle(amber).padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(message(reset: reset, passed: passed, auto: auto))
                    .font(.scaled(14)).foregroundStyle(amber)
                ForEach(continueOptions) { a in
                    link("Continue with \(a.label)") {
                        do {
                            try await store.continueThread(threadId: thread.id, accountId: a.id)
                            await store.refreshShell()
                        } catch { self.error = "Could not continue with \(a.label)." }
                    }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("fd.limit.continueWith.\(a.id)")
                }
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
                            // [threads-B] Keeps the link, disabled once the reset passed; a late tap explains why.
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
                    Text(error).font(.scaled(14)).foregroundStyle(MStyle.danger).accessibilityAddTraits(.isStaticText)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(MStyle.screen, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(amber.opacity(0.25), lineWidth: 1))
        // Accounts added since launch (another device, Settings) are offered too.
        .task(id: thread.id) { await store.refreshProviderAccounts() }
    }

    /// Other accounts of the thread's provider, unless the limit setting is "Wait".
    private var continueOptions: [ProviderAccount] {
        guard ContinueOptions.showsOffers(limitAction: store.settings?.limitAction ?? "offer") else { return [] }
        return ContinueOptions.accounts(threadInstance: thread.providerInstanceId, accounts: store.providerAccounts, now: Date())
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
            Text(label).font(.scaled(14, weight: .medium)).foregroundStyle(MStyle.primary)
        }
        .buttonStyle(.plain)
    }
}
