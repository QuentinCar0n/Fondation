import FondationKit
import Network
import Observation
import SwiftUI

// Offline-first thread screen (iMessage / T3 style). A thread never waits for its environment:
// - its cached transcript (FondationKit ThreadPageCache) shows at once, or a skeleton of the
//   timeline on a first open (MobileThreadSkeleton);
// - the connection state is a compact pill above the composer (MobileThreadConnectionStatus):
//   "Connecting to <machine>…", then "Reconnecting… 0:12", then after 15 s a card
//   "Can't reach <machine>" with the reason when known and Retry / Connections;
// - messages typed meanwhile wait in the outbox ("Will send when connected", MobileThreadOutbox).
// Phases and the machine name come from MobileConnectionPhase and `environmentLabel`, like the
// other connection notices (MobileScreensConnectionNotice.swift).
// Test hook (DEBUG): FONDATION_TEST_CONNECTION_ESCALATE_S overrides the 15 s before the card.

/// Network path of the device, for "This device is offline".
@MainActor @Observable
final class MobileNetworkPath {
    static let shared = MobileNetworkPath()
    private(set) var available = true
    @ObservationIgnored private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { path in
            let ok = path.status == .satisfied
            Task { @MainActor in
                if MobileNetworkPath.shared.available != ok { MobileNetworkPath.shared.available = ok }
            }
        }
        monitor.start(queue: DispatchQueue(label: "fondation.mobile.network-path"))
    }
}

struct MobileThreadConnectionStatus: View {
    let store: FondationStoreViewModel
    @State private var showBackOnline = false
    @State private var wasOffline = false

    var body: some View {
        let phase = MobileConnectionPhase.of(store)
        ZStack {
            if phase != .connected {
                // A very short drop (back from the background, tunnel resuming) stays invisible.
                MobileAfterDisconnectDelay(delay: 0.8) {
                    MobileThreadConnectionStatusBody(store: store, phase: phase)
                        .onAppear { wasOffline = true }
                }
            } else if showBackOnline {
                backOnline.transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(.spring(duration: 0.35, bounce: 0.1), value: phase)
        .animation(.easeOut(duration: 0.25), value: showBackOnline)
        .onChange(of: phase) { _, new in
            guard new == .connected, wasOffline else { return }
            wasOffline = false
            showBackOnline = true
            Task {
                try? await Task.sleep(for: .seconds(1.6))
                showBackOnline = false
            }
        }
    }

    private var backOnline: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(T3M.emerald)
            Text("Connected to \(store.environmentLabel)")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(T3M.muted).lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(.regularMaterial, in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

/// Inserted when the connection is lost: its elapsed time starts with it.
private struct MobileThreadConnectionStatusBody: View {
    let store: FondationStoreViewModel
    let phase: MobileConnectionPhase
    @State private var since = Date()
    @State private var retrying = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static var escalateAfter: TimeInterval {
        #if DEBUG
        if let s = UserDefaults.standard.string(forKey: "FONDATION_TEST_CONNECTION_ESCALATE_S")
            ?? ProcessInfo.processInfo.environment["FONDATION_TEST_CONNECTION_ESCALATE_S"], let v = Double(s) { return v }
        #endif
        return 15
    }

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { ctx in
            let elapsed = max(0, ctx.date.timeIntervalSince(since))
            let stuck = phase == .unavailable || elapsed >= Self.escalateAfter
            Group {
                if stuck { troubleCard } else { pill(elapsed: elapsed) }
            }
            .transition(.opacity.combined(with: .move(edge: .bottom)))
            .animation(.spring(duration: 0.4, bounce: 0.12), value: stuck)
        }
    }

    private var machine: String { store.environmentLabel }

    // MARK: Compact pill

    private func pill(elapsed: TimeInterval) -> some View {
        let reconnecting = phase == .reconnecting
        return Button { retry() } label: {
            HStack(spacing: 8) {
                MobileStatusPulse(color: T3M.warning, animated: !reduceMotion)
                Text(reconnecting ? "Reconnecting…" : "Connecting to \(machine)…")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(T3M.fg.opacity(0.85))
                    .lineLimit(1).truncationMode(.middle)
                if reconnecting, elapsed >= 2 {
                    Text(Self.clock(elapsed))
                        .font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(T3M.muted)
                        .contentTransition(.numericText())
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().stroke(T3M.fg.opacity(0.06), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(reconnecting ? "Reconnecting to \(machine)" : "Connecting to \(machine)")
        .accessibilityHint("Retries the connection now")
    }

    static func clock(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: Can't reach card

    private var trouble: ConnectionTrouble? {
        var relayFailure: String?
        if store.baseURL.host() == "127.0.0.1", let port = store.baseURL.port,
           case .failed(let msg)? = AccountStore.shared.relayPhase(port: port) { relayFailure = msg }
        return ConnectionTrouble.classify(machine: machine, networkAvailable: MobileNetworkPath.shared.available,
                                          relayFailure: relayFailure, requestError: store.lastError)
    }

    private var troubleIcon: String {
        switch trouble {
        case .noNetwork: return "wifi.exclamationmark"
        case .macUnreachable, .notRunning: return "laptopcomputer.slash"
        case .relayDown: return "icloud.slash"
        default: return "bolt.horizontal.circle"
        }
    }

    private var troubleCard: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: troubleIcon)
                .font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.warning)
                .frame(width: 32, height: 32)
                .background(T3M.warning.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text("Can't reach \(machine)")
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(T3M.fg).lineLimit(1)
                Text(trouble?.message ?? "The app keeps retrying. Messages you send now wait on this device.")
                    .font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            VStack(spacing: 6) {
                Button { retry() } label: {
                    HStack(spacing: 5) {
                        if retrying { ProgressView().controlSize(.mini).tint(.black) }
                        Text(retrying ? "Retrying" : "Retry").font(.system(size: 12, weight: .semibold)).foregroundStyle(.black)
                    }
                    .padding(.horizontal, 12).frame(minWidth: 92, minHeight: 30)
                    .background(Capsule().fill(Color.white))
                }
                .buttonStyle(.plain)
                .disabled(retrying)
                Button { MobileScreens.push(.environments) } label: {
                    Text("Connections").font(.system(size: 12, weight: .semibold)).foregroundStyle(T3M.fg)
                        .padding(.horizontal, 12).frame(minWidth: 92, minHeight: 30)
                        .overlay(Capsule().stroke(T3M.fg.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(T3M.fg.opacity(0.08), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    private func retry() {
        retrying = true
        store.retryConnectionNow()
        Task {
            try? await Task.sleep(for: .seconds(2))
            retrying = false
        }
    }
}

/// Dot that breathes while something is under way (static with Reduce Motion).
struct MobileStatusPulse: View {
    let color: Color
    let animated: Bool
    @State private var on = false

    var body: some View {
        ZStack {
            if animated {
                Circle().fill(color.opacity(0.35)).frame(width: 12, height: 12)
                    .scaleEffect(on ? 1 : 0.4).opacity(on ? 0 : 1)
                    .animation(.easeOut(duration: 1.3).repeatForever(autoreverses: false), value: on)
            }
            Circle().fill(color).frame(width: 6, height: 6)
        }
        .frame(width: 12, height: 12)
        .onAppear { on = true }
        .accessibilityHidden(true)
    }
}

/// First open of a thread with nothing cached: the shape of a conversation, shimmering, instead
/// of a blank page. Reduce Motion keeps it still.
struct MobileThreadSkeleton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -1

    private struct Bubble: Identifiable { let id: Int; let user: Bool; let lines: [CGFloat] }
    private let bubbles: [Bubble] = [
        .init(id: 0, user: true, lines: [0.55]),
        .init(id: 1, user: false, lines: [0.92, 0.86, 0.6]),
        .init(id: 2, user: true, lines: [0.4]),
        .init(id: 3, user: false, lines: [0.9, 0.95, 0.78, 0.45]),
        .init(id: 4, user: true, lines: [0.62, 0.3]),
        .init(id: 5, user: false, lines: [0.88, 0.5]),
    ]

    var body: some View {
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 22) {
                ForEach(bubbles) { b in bubble(b, width: geo.size.width) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .mask(LinearGradient(colors: [.black, .black, .black.opacity(0.2)], startPoint: .top, endPoint: .bottom))
            .overlay {
                if !reduceMotion {
                    LinearGradient(colors: [.clear, T3M.fg.opacity(0.07), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width * 0.6)
                        .offset(x: phase * geo.size.width * 1.2)
                        .blendMode(.plusLighter)
                        .allowsHitTesting(false)
                }
            }
            .clipped()
        }
        .frame(height: 520)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) { phase = 1 }
        }
        .accessibilityElement()
        .accessibilityLabel("Loading conversation")
    }

    @ViewBuilder
    private func bubble(_ b: Bubble, width: CGFloat) -> some View {
        let fill = T3M.fg.opacity(0.07)
        if b.user {
            HStack {
                Spacer(minLength: width * 0.3)
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(b.lines.enumerated()), id: \.offset) { _, f in
                        Capsule().fill(T3M.fg.opacity(0.12)).frame(width: max(60, width * 0.6 * f), height: 10)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 12)
                .background(fill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(b.lines.enumerated()), id: \.offset) { _, f in
                    Capsule().fill(fill).frame(width: width * f, height: 10)
                }
            }
        }
    }
}
