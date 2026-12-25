import FondationKit
import SwiftUI

// Connection status, one quiet component (owner review 2026-12-20). It replaces the capsules that
// floated over the thread, the landing and the lists:
// - `MobileConnectionStatusBar`: a slim chip under the header, in the page's top safe area, so it
//   never covers content. One status at a time: "Reconnecting to <Mac> 0:12", "<Mac> is offline",
//   "No Mac connected", "Signed out", a short "Connected to <Mac>". In a thread whose turn was running it adds
//   "Last seen working" (the line above the composer no longer says it). "Retry" is a small text
//   action; a tap on the chip shows the cause and Computers.
// - `MobileFailureState`: the one empty state for a page that cannot load (Bots, the chats list...):
//   a soft symbol, a short title, one line of help and one quiet button, "Pair a Mac" when no Mac
//   is paired, "Sign in" when the account that reaches the Mac is signed out, "Try again" when the
//   paired Mac does not answer.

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

    /// The Mac in use is reached through Fondation Connect and this device is signed out: no tunnel
    /// can open, so the Mac looks offline while it is not, and only signing in helps.
    static func signedOut(_ store: FondationStoreViewModel) -> Bool {
        let account = AccountStore.shared
        return signedOut(url: store.baseURL, connected: store.isConnected, signedIn: account.isSignedIn,
                         accountReadable: account.unavailable == nil,
                         connectURLs: UserDefaults.standard.dictionary(forKey: "fondation.mobile.connectHosts") ?? [:])
    }

    /// `connectURLs`: the loopback addresses of the account's machines (`MobileAccountPresentation`).
    nonisolated static func signedOut(url: URL, connected: Bool, signedIn: Bool, accountReadable: Bool,
                                      connectURLs: [String: Any]) -> Bool {
        !connected && !signedIn && accountReadable && connectURLs[url.absoluteString] != nil
    }

    static let signInHelp = "Sign in to Fondation Connect to reach your Mac."

    static func openWelcome() { NotificationCenter.default.post(name: .mobileShowWelcome, object: nil) }
}

extension View {
    /// The connection chip under this page's header (landing, full list, thread). `visible` false: the
    /// page has nothing loaded and says itself that the Mac does not answer. `newChat`: the page has the composer of a new
    /// chat.
    func mobileConnectionStatus(_ store: FondationStoreViewModel, threadId: String? = nil, newChat: Bool = false, visible: Bool = true) -> some View {
        safeAreaInset(edge: .top, spacing: 0) { if visible { MobileConnectionStatusBar(store: store, threadId: threadId, newChat: newChat) } }
    }
}

/// Where the header of the page on screen ends, its chip included. A banner that floats over the whole app stands under it:
/// over the header, it took the taps of Back (#18).
@MainActor @Observable
final class MobileHeaderRoom {
    static let shared = MobileHeaderRoom()
    /// Lower edge of each header on screen, in the window: two on an iPad with its sidebar.
    fileprivate(set) var ends: [UUID: CGFloat] = [:]

    /// Points between the top of the safe area (`top`, in the window) and the banner. A page that says nothing has a plain bar.
    static func height(_ ends: some Sequence<CGFloat>, top: CGFloat) -> CGFloat { max(52, (ends.max() ?? 0) - top) }
}

extension EnvironmentValues {
    /// False for a page of the pager that waits beside the screen, alive and laid out: its header counts for nothing.
    @Entry var mobilePageOnScreen = true
}

private struct HeaderEnd: ViewModifier {
    @State private var id = UUID()
    @State private var end: CGFloat?
    @State private var covered = false
    @Environment(\.mobilePageOnScreen) private var onScreen

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { end = $0; tell() }
            .onAppear { covered = false; tell(covered: false) } // back from a page above
            .onDisappear { covered = true; tell(covered: true) }
            .onChange(of: onScreen) { tell() }
    }

    private func tell(covered: Bool? = nil) {
        MobileHeaderRoom.shared.ends[id] = onScreen && !(covered ?? self.covered) ? end : nil
    }
}

private struct UnderHeader: ViewModifier {
    @State private var top: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let height = MobileHeaderRoom.height(MobileHeaderRoom.shared.ends.values, top: top)
        content
            .padding(.top, height)
            .animation(reduceMotion ? nil : MobileMotion.spring, value: height) // with the chip that comes or goes
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { top = $0 }
    }
}

extension View {
    /// A banner over the whole app: below the header of the page on screen.
    func underMobileHeader() -> some View { modifier(UnderHeader()) }
}

struct MobileConnectionStatusBar: View {
    let store: FondationStoreViewModel
    var threadId: String? = nil
    var newChat = false
    private var presence = MobileConnectionPresence.shared
    @State private var retrying = false
    @State private var expanded = false
    @State private var signingIn = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(store: FondationStoreViewModel, threadId: String? = nil, newChat: Bool = false) {
        self.store = store
        self.threadId = threadId
        self.newChat = newChat
    }

    private enum Tone { case progress, failure, success, neutral }

    private struct Shown: Equatable {
        var tone: Tone
        var title: String
        var clock: Bool = false
        var retry: Bool = true
        var pair: Bool = false
        var signIn: Bool = false
    }

    private var machine: String { store.presenceMachineName }

    /// What the chip says now, nil when all is well.
    private var shown: Shown? {
        if MobilePairingState.unpaired(store) && store.hasAttemptedConnection {
            return Shown(tone: .neutral, title: "No Mac connected", retry: false, pair: true)
        }
        if MobilePairingState.signedOut(store) && store.hasAttemptedConnection {
            return Shown(tone: .neutral, title: "Signed out", retry: false, signIn: true)
        }
        // The composer of this page says it of its dictation: one message for one cut (#18).
        if threadId != nil || newChat, MobileDictationNote.saysConnection(threadId: threadId, store) { return nil }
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
        VStack(spacing: 0) { // a stack, not a Group: the task of an empty Group never starts
            if let shown {
                chip(shown)
                    .padding(.top, 4)
                    .padding(.bottom, 6)
                    .frame(maxWidth: .infinity)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                    .mobileSignInSheet($signingIn)
            }
        }
        .animation(reduceMotion ? nil : MobileMotion.spring, value: shown)
        .animation(reduceMotion ? nil : MobileMotion.spring, value: expanded)
        .modifier(HeaderEnd())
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
                if hasAction(s) { action(s) }
            }
            if expanded && s.tone != .success {
                Text(detailLine(s)).textFont(12.5).foregroundStyle(MStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if s.retry {
                    Button { MobileScreens.push(.environments) } label: {
                        Text("Computers").textFont(12.5, weight: .semibold).foregroundStyle(MStyle.primary)
                            .frame(minHeight: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, hasAction(s) ? 4 : 12)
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
        .accessibilityAction(named: s.pair ? "Connect a Mac" : (s.signIn ? "Sign in" : "Retry now")) { act(s) }
        .accessibilityIdentifier("fd.connection.banner")
    }

    @ViewBuilder
    private func titleText(_ s: Shown) -> some View {
        let suffix = lastSeenWorking && s.tone == .failure ? " · last seen working" : ""
        if s.clock {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text("\(s.title)  \(ConnectionPresence.clock(presence.model.elapsed(at: ctx.date)))\(suffix)")
                    .monospacedDigit()
                    .textFont(13, weight: .medium).foregroundStyle(MStyle.fg)
                    .lineLimit(expanded ? 3 : 1)
            }
        } else {
            Text(s.title + suffix).textFont(13, weight: .medium).foregroundStyle(MStyle.fg)
                .lineLimit(expanded ? 3 : 1)
        }
    }

    private func hasAction(_ s: Shown) -> Bool { s.retry || s.pair || s.signIn }

    private func act(_ s: Shown) {
        if s.pair { MobilePairingState.openWelcome() } else if s.signIn { signingIn = true } else { retry() }
    }

    private func action(_ s: Shown) -> some View {
        Button { act(s) } label: {
            Text(s.pair ? "Connect" : (s.signIn ? "Sign in" : (retrying ? "Retrying…" : "Retry")))
                .textFont(13, weight: .semibold)
                .foregroundStyle(MStyle.primary)
                .padding(.horizontal, 10)
                .frame(minHeight: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(retrying)
        .accessibilityIdentifier(s.pair ? "fd.connection.pair" : (s.signIn ? "fd.connection.signin" : "fd.connection.retry"))
    }

    private func detailLine(_ s: Shown) -> String {
        if s.pair { return "Pair this iPhone with the code on your Mac, or sign in to Fondation Connect." }
        if s.signIn { return MobilePairingState.signInHelp }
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

    @State private var signingIn = false

    private var unpaired: Bool { MobilePairingState.unpaired(store) }
    private var signedOut: Bool { !unpaired && MobilePairingState.signedOut(store) }

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: unpaired ? "laptopcomputer.and.iphone" : (signedOut ? "person.crop.circle" : "wifi.slash"))
                .glyphFont(26, weight: .light)
                .foregroundStyle(MStyle.muted)
                .frame(width: 56, height: 56)
                .background(MStyle.fg.opacity(0.05), in: Circle())
                .accessibilityHidden(true)
                .padding(.bottom, 4)
            Text(unpaired ? "Connect your Mac" : (signedOut ? "Signed out" : "Can't reach your Mac"))
                .textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(help)
                .textFont(14).foregroundStyle(MStyle.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                if unpaired { MobilePairingState.openWelcome(); return }
                if signedOut { signingIn = true; return }
                Haptics.tap()
                retrying = true
                onRetry()
                Task { try? await Task.sleep(for: .seconds(1.5)); retrying = false }
            } label: {
                Text(unpaired ? "Pair a Mac" : (signedOut ? "Sign in" : (retrying ? "Trying…" : "Try again")))
                    .textFont(15, weight: .semibold)
                    .foregroundStyle(MStyle.fg)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 44)
                    .background(MStyle.fg.opacity(0.07), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(retrying)
            .padding(.top, 8)
            .accessibilityIdentifier(unpaired ? "fd.failure.pair" : (signedOut ? "fd.failure.signin" : "fd.failure.retry"))
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 40)
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.failure.state")
        .mobileSignInSheet($signingIn)
    }

    private var help: String {
        if unpaired { return "Pair this iPhone with the code on your Mac, or sign in to Fondation Connect." }
        if signedOut { return MobilePairingState.signInHelp }
        let base = "Check that your Mac is awake and Fondation is open."
        return context.map { "\($0) \(base)" } ?? base
    }
}

private extension View {
    /// Sign-in over the page, closed as soon as the account is there.
    func mobileSignInSheet(_ shown: Binding<Bool>) -> some View {
        sheet(isPresented: shown) {
            NavigationStack {
                MobileAccountSignIn()
                    .navigationTitle("Sign in")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { shown.wrappedValue = false } }
                    }
            }
            .accessibilityIdentifier("fd.account.signin")
            .onChange(of: AccountStore.shared.isSignedIn) { _, on in if on { shown.wrappedValue = false } }
        }
    }
}
