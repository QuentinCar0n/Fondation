import FondationKit
import SwiftUI

// Connection status, one quiet component (owner review 2026-12-20). It replaces the capsules that
// floated over the thread, the landing and the lists:
// - `MobileConnectionStatusBar`: a slim chip under the header, in the page's top safe area, so it
//   never covers content. One status at a time: "Reconnecting to <Mac> 0:12", "<Mac> is offline",
//   "No Mac connected", a short "Connected to <Mac>". In a thread whose turn was running it adds
//   "Last seen working" (the line above the composer no longer says it). "Retry" is a small text
//   action; a tap on the chip shows the cause and Computers.
// - `MobileFailureState`: the one empty state for a page that cannot load (Bots, the chats list...):
//   a soft symbol, a short title, one line of help and one quiet button, "Pair a Mac" when no Mac
//   is paired, "Try again" when the paired Mac does not answer.

extension Notification.Name {
    /// Opens the welcome / pairing screen from anywhere (the root presents it).
    static let mobileShowWelcome = Notification.Name("fondation.mobile.showWelcome")
}

@MainActor
enum MobilePairingState {
    /// No paired Mac and no Fondation account on this iPhone: nothing to reconnect to.
    static func unpaired(_ store: FondationStoreViewModel) -> Bool {
        MobileEnvironmentStore.shared.saved.isEmpty && !AccountStore.shared.isSignedIn && !store.isConnected
    }

    static func openWelcome() { NotificationCenter.default.post(name: .mobileShowWelcome, object: nil) }
}

extension View {
    /// The connection chip under this page's header (landing, full list, thread).
    func mobileConnectionStatus(_ store: FondationStoreViewModel, threadId: String? = nil) -> some View {
        safeAreaInset(edge: .top, spacing: 0) { MobileConnectionStatusBar(store: store, threadId: threadId) }
    }
}

struct MobileConnectionStatusBar: View {
    let store: FondationStoreViewModel
    var threadId: String? = nil
    private var presence = MobileConnectionPresence.shared
    @State private var retrying = false
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(store: FondationStoreViewModel, threadId: String? = nil) {
        self.store = store
        self.threadId = threadId
    }

    private enum Tone { case progress, failure, success, neutral }

    private struct Shown: Equatable {
        var tone: Tone
        var title: String
        var clock: Bool = false
        var retry: Bool = true
        var pair: Bool = false
    }

    private var machine: String { store.presenceMachineName }

    /// What the chip says now, nil when all is well.
    private var shown: Shown? {
        if MobilePairingState.unpaired(store) && store.hasAttemptedConnection {
            return Shown(tone: .neutral, title: "No Mac connected", retry: false, pair: true)
        }
        switch presence.level {
        case .calm:
            return presence.backOnline ? Shown(tone: .success, title: "Connected to \(machine)", retry: false) : nil
        case .reconnecting:
            return Shown(tone: .progress, title: presence.title(machine: machine) ?? "Reconnecting to \(machine)", clock: true)
        case .offline:
            return Shown(tone: .failure, title: presence.title(machine: machine) ?? "\(machine) is offline")
        }
    }

    /// A turn of this thread was running when the Mac went away.
    private var lastSeenWorking: Bool {
        guard let threadId, !store.isConnected,
              let thread = store.shell?.activeThreads.first(where: { $0.id == threadId }) else { return false }
        let items = store.currentPage?.thread.id == threadId ? store.currentPage?.items ?? [] : []
        return ThreadStatusLine.of(thread: thread, items: items)?.kind == .working
    }

    var body: some View {
        Group {
            if let shown {
                chip(shown)
                    .padding(.top, 4)
                    .padding(.bottom, 6)
                    .frame(maxWidth: .infinity)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(reduceMotion ? nil : MobileMotion.spring, value: shown)
        .animation(reduceMotion ? nil : MobileMotion.spring, value: expanded)
        .task { presence.attach(store) }
        .onChange(of: shown == nil) { _, gone in if gone { expanded = false } }
    }

    private func color(_ tone: Tone) -> Color {
        switch tone {
        case .progress: FStatus.needsYouColor
        case .failure: FondationPalette.diffRed
        case .success: .green
        case .neutral: MStyle.muted
        }
    }

    private func chip(_ s: Shown) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle().fill(color(s.tone)).frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                titleText(s)
                if s.retry || s.pair { action(s) }
            }
            if expanded && s.tone != .success {
                Text(detailLine(s)).font(.scaled(12.5)).foregroundStyle(MStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if !s.pair {
                    Button { MobileScreens.push(.environments) } label: {
                        Text("Computers").font(.scaled(12.5, weight: .semibold)).foregroundStyle(MStyle.primary)
                            .frame(minHeight: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, s.retry || s.pair ? 4 : 12)
        .frame(minHeight: 30)
        .background(MStyle.fg.opacity(0.06), in: RoundedRectangle(cornerRadius: expanded ? 14 : 15, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .onTapGesture { if s.tone != .success { Haptics.tap(); expanded.toggle() } }
        .padding(.horizontal, 20)
        .mobileHostActionsHook(store: store) // long press: Relaunch Mac app / Restart service
        // E2E contract (scripts/e2e-user/CONTRACT.md): the connection status.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spoken(s))
        .accessibilityHint(s.tone == .success ? "" : "Double tap for details")
        .accessibilityAction(named: s.pair ? "Connect a Mac" : "Retry now") { s.pair ? MobilePairingState.openWelcome() : retry() }
        .accessibilityIdentifier("fd.connection.banner")
    }

    @ViewBuilder
    private func titleText(_ s: Shown) -> some View {
        let suffix = lastSeenWorking && s.tone == .failure ? " · last seen working" : ""
        if s.clock {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text("\(s.title)  \(ConnectionPresence.clock(presence.model.elapsed(at: ctx.date)))\(suffix)")
                    .monospacedDigit()
                    .font(.scaled(13, weight: .medium)).foregroundStyle(MStyle.fg)
                    .lineLimit(expanded ? 3 : 1)
            }
        } else {
            Text(s.title + suffix).font(.scaled(13, weight: .medium)).foregroundStyle(MStyle.fg)
                .lineLimit(expanded ? 3 : 1)
        }
    }

    private func action(_ s: Shown) -> some View {
        Button {
            if s.pair { MobilePairingState.openWelcome() } else { retry() }
        } label: {
            Text(s.pair ? "Connect" : (retrying ? "Retrying…" : "Retry"))
                .font(.scaled(13, weight: .semibold))
                .foregroundStyle(MStyle.primary)
                .padding(.horizontal, 10)
                .frame(minHeight: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(retrying)
        .accessibilityIdentifier(s.pair ? "fd.connection.pair" : "fd.connection.retry")
    }

    private func detailLine(_ s: Shown) -> String {
        if s.pair { return "Pair this iPhone with the code on your Mac, or sign in to Fondation Connect." }
        return ConnectionPresence.cause(store.presenceTrouble, deviceOnline: presence.model.deviceOnline)
    }

    private func spoken(_ s: Shown) -> String {
        var parts = [s.title]
        if lastSeenWorking && s.tone == .failure { parts.append("Last seen working") }
        if expanded { parts.append(detailLine(s)) }
        return parts.joined(separator: ". ")
    }

    private func retry() {
        Haptics.tap()
        retrying = true
        store.retryConnectionNow()
        Task {
            try? await Task.sleep(for: .seconds(2))
            retrying = false
        }
    }
}

// MARK: - Failure state

/// The one empty state for a page that cannot load: small soft symbol, short title, one line of
/// help, one quiet button. With no Mac paired it offers "Pair a Mac" (the welcome screen); with a
/// paired Mac that does not answer, "Try again".
struct MobileFailureState: View {
    let store: FondationStoreViewModel
    /// What the page needed from the Mac, for the help line ("Your bots live on your Mac.").
    var context: String? = nil
    let onRetry: () -> Void
    @State private var retrying = false

    private var unpaired: Bool { MobilePairingState.unpaired(store) }

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: unpaired ? "laptopcomputer.and.iphone" : "wifi.slash")
                .font(.scaled(26, weight: .light))
                .foregroundStyle(MStyle.muted)
                .frame(width: 56, height: 56)
                .background(MStyle.fg.opacity(0.05), in: Circle())
                .accessibilityHidden(true)
                .padding(.bottom, 4)
            Text(unpaired ? "Connect your Mac" : "Can't reach your Mac")
                .font(.scaled(17, weight: .semibold)).foregroundStyle(MStyle.fg)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(help)
                .font(.scaled(14)).foregroundStyle(MStyle.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                if unpaired { MobilePairingState.openWelcome(); return }
                Haptics.tap()
                retrying = true
                onRetry()
                Task { try? await Task.sleep(for: .seconds(1.5)); retrying = false }
            } label: {
                Text(unpaired ? "Pair a Mac" : (retrying ? "Trying…" : "Try again"))
                    .font(.scaled(15, weight: .semibold))
                    .foregroundStyle(MStyle.fg)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 44)
                    .background(MStyle.fg.opacity(0.07), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(retrying)
            .padding(.top, 8)
            .accessibilityIdentifier(unpaired ? "fd.failure.pair" : "fd.failure.retry")
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 40)
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.failure.state")
    }

    private var help: String {
        if unpaired { return "Pair this iPhone with the code on your Mac, or sign in to Fondation Connect." }
        let base = "Check that your Mac is awake and Fondation is open."
        return context.map { "\($0) \(base)" } ?? base
    }
}
