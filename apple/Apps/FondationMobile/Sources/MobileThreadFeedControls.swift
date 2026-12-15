import SwiftUI
import FondationKit

/// T3 iOS ThreadFeed.tsx : `ThreadFeedLoadEarlierControl` ("Load earlier activity", icône chevron.up,
/// "Loading earlier activity…" pendant le chargement) et `ThreadFeedGapControl` ("Load skipped activity",
/// icône ellipsis). Bouton secondaire T3 (pilule grise) centré au-dessus du fil.
struct MobileFeedHistoryButton: View {
    let title: String
    let loadingTitle: String
    let icon: String
    let loading: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if loading {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                }
                Text(loading ? loadingTitle : title).font(.system(size: 14, weight: .medium))
            }
            .foregroundStyle(T3M.fg)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Capsule().fill(Color.white.opacity(0.08)))
            .overlay(Capsule().stroke(Color.white.opacity(0.06), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(loading)
        .frame(maxWidth: .infinity)
        .padding(.bottom, 12)
        .accessibilityLabel(title)
    }
}

/// Fenêtre plus ancienne du fil : garde à l'écran le bloc qui était en tête (pas de saut vers la fin).
@MainActor
final class MobileEarlierHistory {
    static let shared = MobileEarlierHistory()
    /// id du bloc à garder en haut après le chargement ; la remontée automatique vers la fin est sautée.
    var anchorBlockId: String?

    func load(store: FondationStoreViewModel, page: TimelinePage, anchor: String?, loading: Binding<Bool>) {
        guard !loading.wrappedValue, page.hasEarlier else { return }
        let before = page.gapBeforeOrdinal ?? page.items.first?.ordinal
        guard let before else { return }
        anchorBlockId = anchor
        loading.wrappedValue = true
        Task {
            await store.loadThread(page.thread.id, includeDiff: false, beforeOrdinal: before)
            loading.wrappedValue = false
        }
    }
}

/// T3 ThreadDetailScreen.tsx `lifecycleLine` (thread en snooze) : icône alarm, "Snoozed" ou
/// "Snoozed, <durée> left", puis "Wake now" ("Waking..." pendant l'envoi). Ligne de statut en fin de fil,
/// comme la ligne "Running N subagents · Stop".
struct MobileLifecycleLine: View {
    let store: FondationStoreViewModel
    let thread: ThreadSummary
    @State private var pending = false

    static func left(untilMs: Int64, nowMs: Int64) -> String? {
        let s = (untilMs - nowMs) / 1000
        guard s > 0 else { return nil }
        // Snooze "indéfini" (T3 isIndefiniteSnooze : au-delà de 100 ans) : pas de durée.
        if s > 100 * 365 * 86_400 { return nil }
        if s < 3600 { return "\(max(1, s / 60))m" }
        if s < 86_400 { return "\(s / 3600)h" }
        return "\(s / 86_400)d"
    }

    /// État affiché : snooze en cours, snooze échu non vu (T3 `woke`), ou fil réglé (T3 `settled`).
    private enum LifecycleState { case snoozed(String), woke, settled }

    private var state: LifecycleState? {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        if let until = thread.snoozedUntilMs {
            if until > now { return .snoozed(Self.left(untilMs: until, nowMs: now).map { "Snoozed, \($0) left" } ?? "Snoozed") }
            return .woke
        }
        // Fil réglé : déjà couvert par le pied "Settled" de MobileShell (settledFooter).
        return nil
    }

    var body: some View {
        if let state {
            let (icon, label, action, busy): (String, String, String, String) = switch state {
            case .snoozed(let l): ("alarm", l, "Wake now", "Waking...")
            case .woke: ("alarm", "Woke from snooze", "Dismiss", "Dismissing...")
            case .settled: ("checkmark.circle", "Settled", "Un-settle", "Un-settling...")
            }
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: icon).font(.system(size: 12))
                    Text(label).font(.system(size: 12, weight: .medium)).lineLimit(1)
                }
                .foregroundStyle(T3M.muted)
                .accessibilityElement(children: .combine)
                Text("·").font(.system(size: 12)).foregroundStyle(T3M.muted).accessibilityHidden(true)
                Button {
                    pending = true
                    Task {
                        let failure: String?
                        if case .settled = state {
                            failure = await store.settleThreadReporting(thread.id, settled: false)
                            if failure == nil { await store.refreshShell(); await store.refreshSettledThreads() }
                        } else {
                            // Wake now et Dismiss effacent tous deux l'échéance du snooze.
                            failure = await store.wakeThreadReporting(thread.id)
                        }
                        pending = false
                        // [ios-parity2] T3 ThreadDetailScreen : échec du réveil / un-settle.
                        if let failure = failure ?? (MobileThreadB2Test.on("thread-update-fail") ? "Try again." : nil) {
                            MobileThreadPRLinks.alert("Could not update thread", failure)
                        }
                    }
                } label: {
                    Text(pending ? busy : action).font(.system(size: 12, weight: .medium)).foregroundStyle(T3M.fg)
                }
                .buttonStyle(.plain)
                .disabled(pending)
                .accessibilityLabel(action)
            }
            .padding(.horizontal, 4).padding(.vertical, 4)
        }
    }
}
