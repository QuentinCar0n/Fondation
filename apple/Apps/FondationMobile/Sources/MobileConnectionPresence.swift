import FondationKit
import Observation
import SwiftUI
import UIKit

// One visible connection model for the whole app (design review IOS-1). Every screen reads
// `MobileConnectionPresence.shared`, fed once from the store and the network path, so a weak
// network shows the same words, the same delays and the same component everywhere:
// - calm (connected, or down less than 3 s): nothing, the home screen included (minimal home,
//   2026-12-19: silence when all is well; "Connected to <Mac>" shows only when it comes back);
// - reconnecting (3 to 20 s): one glass capsule "Reconnecting to <Mac>  0:12" with Retry;
// - offline (over 20 s, or no network on the device): the same slim capsule in red with Retry;
//   a tap opens Computers, a long press shows the cause.
// The thread shows it above the composer, the home screen under the brand, the lists as a short
// pill by their title, full screens (terminal, review, files) in their middle.
// Test hook (DEBUG): FONDATION_TEST_CONNECTION_ESCALATE_S shortens the 20 s before the card.

@MainActor @Observable
final class MobileConnectionPresence {
    static let shared = MobileConnectionPresence()

    private(set) var model: ConnectionPresence
    private(set) var level: ConnectionPresence.Level = .calm
    /// A short "Connected to <Mac>" after a visible drop.
    private(set) var backOnline = false
    @ObservationIgnored private weak var store: FondationStoreViewModel?
    @ObservationIgnored private var edgeTimer: Task<Void, Never>?
    @ObservationIgnored private var backOnlineTask: Task<Void, Never>?

    private init() {
        model = ConnectionPresence(offlineAfter: Self.offlineAfterOverride ?? ConnectionPresence.offlineAfterSeconds)
    }

    private static var offlineAfterOverride: TimeInterval? {
        #if DEBUG
        if let s = UserDefaults.standard.string(forKey: "FONDATION_TEST_CONNECTION_ESCALATE_S")
            ?? ProcessInfo.processInfo.environment["FONDATION_TEST_CONNECTION_ESCALATE_S"], let v = Double(s) { return v }
        #endif
        return nil
    }

    static var deviceName: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    /// Starts following a store (idempotent). The app root calls it; every presence view does too.
    func attach(_ store: FondationStoreViewModel) {
        guard self.store !== store else { return }
        self.store = store
        observe()
    }

    private func observe() {
        guard let store else { return }
        let (connected, online) = withObservationTracking {
            (MobileConnectionPhase.of(store) == .connected, MobileNetworkPath.shared.available)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        let before = level
        model.update(connected: connected, deviceOnline: online, now: Date(), lostAt: store.streamLostAt)
        refresh(previous: before)
    }

    private func refresh(previous: ConnectionPresence.Level) {
        let now = Date()
        let new = model.level(at: now)
        if new != level { withAnimation(MobileMotion.spring) { level = new } }
        if previous != .calm, new == .calm, model.downSince == nil { flashBackOnline() }
        edgeTimer?.cancel()
        if let next = model.nextChange(after: now) {
            edgeTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0.05, next.timeIntervalSinceNow)))
                guard !Task.isCancelled, let self else { return }
                self.refresh(previous: self.level)
            }
        }
    }

    private func flashBackOnline() {
        backOnlineTask?.cancel()
        withAnimation(MobileMotion.spring) { backOnline = true }
        backOnlineTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) { self?.backOnline = false }
        }
    }

    func title(machine: String) -> String? {
        model.title(at: Date(), machine: machine, device: Self.deviceName)
    }
}

extension FondationStoreViewModel {
    /// Name of the Mac for connection words: never an address (a Fondation Connect loopback port
    /// becomes the account machine's name).
    var presenceMachineName: String {
        let relay = baseURL.port.flatMap { AccountStore.shared.relayHost(port: $0)?.name }
        return ConnectionMachineName.display(environmentLabel, relayName: baseURL.host() == "127.0.0.1" ? relay : nil)
    }

    /// Why the Mac cannot be reached, when the app can tell.
    var presenceTrouble: ConnectionTrouble? {
        var relayFailure: String?
        if baseURL.host() == "127.0.0.1", let port = baseURL.port,
           case .failed(let msg)? = AccountStore.shared.relayPhase(port: port) { relayFailure = msg }
        return ConnectionTrouble.classify(machine: presenceMachineName, networkAvailable: MobileNetworkPath.shared.available,
                                          relayFailure: relayFailure, requestError: lastError)
    }
}

/// The one place a screen shows the connection: nothing, a capsule, or a card, by level.
struct MobileConnectionPresenceView: View {
    enum Context { case thread, home, screen }

    let store: FondationStoreViewModel
    var context: Context = .thread
    /// Full screens: what loads once the Mac is back ("The terminal loads…").
    var waitingLine: String? = nil
    /// Defaults to retrying the store's connection.
    var onRetry: (() -> Void)? = nil
    private var presence = MobileConnectionPresence.shared
    @State private var retrying = false

    init(store: FondationStoreViewModel, context: Context = .thread, waitingLine: String? = nil, onRetry: (() -> Void)? = nil) {
        self.store = store
        self.context = context
        self.waitingLine = waitingLine
        self.onRetry = onRetry
    }

    var body: some View {
        // Landing, lists and thread show the connection in one quiet chip under their header
        // (MobileConnectionStatus.swift, owner review 2026-12-20): no capsule floats over them.
        // Only full screens (terminal, review, files) keep this view in their middle.
        if context == .screen { screenBody } else { Color.clear.frame(height: 0).task { presence.attach(store) } }
    }

    private var screenBody: some View {
        ZStack {
            switch presence.level {
            case .calm:
                calm
            case .reconnecting, .offline:
                VStack(spacing: 10) {
                    if presence.level == .offline { card.transition(.statusCapsule) } else { capsule.transition(.statusCapsule) }
                    if let waitingLine {
                        Text(waitingLine).font(.footnote).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    }
                }
                // E2E contract (scripts/e2e-user/CONTRACT.md): reconnecting / offline banner.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("fd.connection.banner")
            }
        }
        .animation(MobileMotion.spring, value: presence.level)
        .animation(MobileMotion.spring, value: presence.backOnline)
        .task { presence.attach(store) }
    }

    private var machine: String { store.presenceMachineName }

    @ViewBuilder
    private var calm: some View {
        if presence.backOnline && context != .screen {
            StatusCapsule(tone: .success, title: "Connected to \(machine)")
                .accessibilityElement(children: .combine)
                .transition(.statusCapsule)
        } else if context == .screen && MobileConnectionPhase.of(store) != .connected {
            ProgressView().tint(MStyle.muted)
        }
    }

    private func retry() {
        Haptics.tap()
        retrying = true
        if let onRetry { onRetry() } else { store.retryConnectionNow() }
        Task {
            try? await Task.sleep(for: .seconds(2))
            retrying = false
        }
    }

    // MARK: Reconnecting capsule

    private var capsule: some View {
        let title = presence.title(machine: machine) ?? "Reconnecting to \(machine)"
        return TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let elapsed = presence.model.elapsed(at: ctx.date)
            StatusCapsule(tone: .progress, title: title, detail: ConnectionPresence.clock(elapsed),
                          actionTitle: retrying ? nil : "Retry", action: retrying ? nil : { retry() })
        }
        .accessibilityLabel(title)
        .accessibilityHint("Retry retries the connection now")
    }

    // MARK: Offline card

    private var trouble: ConnectionTrouble? { store.presenceTrouble }

    /// Offline (minimal screens, 2026-12-19): one slim capsule, same shape as the reconnecting one,
    /// with Retry as its only button. A tap on the capsule opens Computers; a long press shows the
    /// cause with Retry and Computers. The two-button card read heavy above the composer.
    private var card: some View {
        let title = presence.title(machine: machine) ?? "\(machine) is offline"
        let cause = ConnectionPresence.cause(trouble, deviceOnline: presence.model.deviceOnline)
        return StatusCapsule(tone: .failure, title: title,
                             actionTitle: retrying ? "Retrying" : "Retry", action: retrying ? {} : { retry() })
            .contentShape(Capsule())
            .onTapGesture { MobileScreens.push(.environments) }
            .contextMenu {
                Section(cause) {
                    Button { retry() } label: { Label("Retry now", systemImage: "arrow.clockwise") }
                    Button { MobileScreens.push(.environments) } label: { Label("Computers", systemImage: "desktopcomputer") }
                }
            }
            .accessibilityLabel(title)
            .accessibilityValue(cause)
            .accessibilityHint("Tap to open Computers")
            .accessibilityAction(named: "Computers") { MobileScreens.push(.environments) }
            .accessibilityAction(named: "Retry now") { retry() }
    }
}

