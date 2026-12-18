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
    /// A drop shorter than this never shows the pill: back from the background, the tunnel
    /// resuming its session or the stream reopening after a network change all take well under
    /// it. Same grace as the store's stale state (`FondationStoreViewModel.staleGraceSeconds`).
    static let pillDelay: Double = 1.5

    /// What is left of `pillDelay` when the pill view is inserted: the phase turns
    /// "reconnecting" only once the store's own grace ran out, so counting from insertion
    /// would show the pill about 3 s after the drop instead of 1.5 s.
    static func remainingPillDelay(lostAt: Date?, now: Date = Date()) -> Double {
        guard let lostAt else { return pillDelay }
        return min(pillDelay, max(0, pillDelay - now.timeIntervalSince(lostAt)))
    }
    let store: FondationStoreViewModel
    @State private var showBackOnline = false
    @State private var wasOffline = false

    var body: some View {
        let phase = MobileConnectionPhase.of(store)
        ZStack {
            if phase != .connected {
                // A very short drop (back from the background, tunnel resuming) stays invisible.
                MobileAfterDisconnectDelay(delay: Self.remainingPillDelay(lostAt: store.streamLostAt), transition: .statusCapsule) {
                    MobileThreadConnectionStatusBody(store: store, phase: phase)
                        .onAppear { wasOffline = true }
                }
            } else if showBackOnline {
                backOnline.transition(.statusCapsule)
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
        StatusCapsule(tone: .success, title: "Connected to \(store.environmentLabel)")
            .accessibilityElement(children: .combine)
    }
}

/// Inserted when the connection is lost: its elapsed time starts with it.
private struct MobileThreadConnectionStatusBody: View {
    let store: FondationStoreViewModel
    let phase: MobileConnectionPhase
    @State private var since = Date()
    @State private var retrying = false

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
                if stuck { troubleCard.transition(.opacity.combined(with: .move(edge: .bottom))) }
                else { pill(elapsed: elapsed).transition(.statusCapsule) }
            }
            .animation(.spring(duration: 0.4, bounce: 0.12), value: stuck)
        }
        // E2E contract (scripts/e2e-user/CONTRACT.md): reconnecting / offline banner.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.connection.banner")
    }

    private var machine: String { store.environmentLabel }

    // MARK: Compact pill

    private func pill(elapsed: TimeInterval) -> some View {
        let reconnecting = phase == .reconnecting
        // Same capsule as the new chat screen (StatusCapsule): explicit Retry instead of a whole
        // tappable pill, elapsed time after 2 s of reconnecting.
        return StatusCapsule(tone: .progress,
                             title: reconnecting ? "Reconnecting…" : "Connecting to \(machine)…",
                             detail: reconnecting && elapsed >= 2 ? Self.clock(elapsed) : nil,
                             actionTitle: retrying ? nil : "Retry", action: retrying ? nil : { retry() })
            .accessibilityLabel(reconnecting ? "Reconnecting to \(machine)" : "Connecting to \(machine)")
            .accessibilityHint("Retry retries the connection now")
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
                        if retrying { ProgressView().controlSize(.mini).tint(T3M.inverseFg) }
                        Text(retrying ? "Retrying" : "Retry").font(.system(size: 12, weight: .semibold)).foregroundStyle(T3M.inverseFg)
                    }
                    .padding(.horizontal, 12).frame(minWidth: 92, minHeight: 30)
                    .background(Capsule().fill(T3M.fg))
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

/// First open of a thread with nothing cached (T3 OpeningThreadLoadingScreen): the shape of a
/// conversation over the whole timeline, anchored at the bottom like the real feed (newest turn
/// just above the composer), so the screen never looks half empty on any size.
///
/// Cheap by construction: every shape is static and drawn once as a mask whose alpha encodes its
/// tone (bubble, text line, code block). Two layers sit under that mask: a flat tint and one wide,
/// soft sweep moved by a single repeating offset animation (no per-frame body, no TimelineView).
/// Reduce Motion drops the sweep and keeps the shapes still.
struct MobileThreadSkeleton: View {
    /// Width of the reading column (the timeline's `colWidth`); the skeleton centers in the space it gets.
    var columnWidth: CGFloat? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sweep = false

    enum Block {
        case user([CGFloat])   // right-aligned bubble, line widths as a fraction of the bubble's max width
        case text([CGFloat])   // assistant paragraph, line widths as a fraction of the column
        case tool(CGFloat)     // tool-call row: glyph, label, trailing detail
        case code([CGFloat])   // code block: short indented lines in a tinted card
    }

    /// One stretch of conversation, oldest first. Repeated upward until the screen is full.
    static let script: [Block] = [
        .user([0.66]),
        .text([0.95, 0.89, 0.97, 0.48]),
        .tool(0.44),
        .tool(0.31),
        .text([0.92, 0.7]),
        .code([0.52, 0.78, 0.64, 0.36]),
        .user([0.82, 0.44]),
        .text([0.96, 0.85, 0.91, 0.94, 0.58]),
        .tool(0.38),
        .text([0.88, 0.4]),
    ]
    /// Rough height of one `script` pass at phone widths, used only to decide how many passes fill the screen.
    private static let scriptHeight: CGFloat = 640

    var body: some View {
        GeometryReader { geo in
            let col = min(columnWidth ?? geo.size.width, geo.size.width)
            let passes = max(1, Int((geo.size.height / Self.scriptHeight).rounded(.up)) + 1)
            ZStack {
                T3M.fg.opacity(0.11)
                if !reduceMotion {
                    LinearGradient(stops: [.init(color: .clear, location: 0),
                                           .init(color: T3M.fg.opacity(0.07), location: 0.35),
                                           .init(color: T3M.fg.opacity(0.11), location: 0.5),
                                           .init(color: T3M.fg.opacity(0.07), location: 0.65),
                                           .init(color: .clear, location: 1)],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width * 0.9)
                        .offset(x: (sweep ? 1 : -1) * geo.size.width)
                }
            }
            .mask {
                VStack(alignment: .leading, spacing: 24) {
                    ForEach(0..<(passes * Self.script.count), id: \.self) { i in
                        block(Self.script[i % Self.script.count], width: col)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: col)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .bottom)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0),
                                             .init(color: .black, location: 0.22),
                                             .init(color: .black, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
            }
            .clipped()
        }
        .allowsHitTesting(false)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 2.2).repeatForever(autoreverses: false)) { sweep = true }
        }
        .accessibilityElement()
        .accessibilityLabel("Opening thread")
        .accessibilityValue("Loading conversation")
    }

    private func bar(_ width: CGFloat, height: CGFloat = 10, alpha: Double = 1) -> some View {
        Capsule().fill(.black.opacity(alpha)).frame(width: max(24, width), height: height)
    }

    @ViewBuilder
    private func block(_ b: Block, width: CGFloat) -> some View {
        switch b {
        case .user(let lines):
            let maxLine = width * 0.62
            HStack(spacing: 0) {
                Spacer(minLength: width * 0.2)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(lines.indices, id: \.self) { i in bar(maxLine * lines[i]) }
                }
                .padding(.horizontal, 16).padding(.vertical, 14)
                .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        case .text(let lines):
            VStack(alignment: .leading, spacing: 10) {
                ForEach(lines.indices, id: \.self) { i in bar(width * lines[i], alpha: 0.72) }
            }
        case .tool(let f):
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.black.opacity(0.6)).frame(width: 14, height: 14)
                bar(width * f, height: 9, alpha: 0.6)
                bar(width * 0.12, height: 9, alpha: 0.35)
                Spacer(minLength: 0)
            }
        case .code(let lines):
            VStack(alignment: .leading, spacing: 10) {
                ForEach(lines.indices, id: \.self) { i in
                    bar((width - 32) * lines[i], height: 8, alpha: 0.7).padding(.leading, i == 1 || i == 2 ? 18 : 0)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}

/// Hosts `MobileThreadSkeleton` over the timeline while a thread's first page loads. It stays invisible
/// for the first 150 ms, so a fast load never flashes a skeleton, then fades in. The caller removes it
/// with an opacity transition when the page arrives: the real feed is already laid out underneath, so
/// the skeleton crossfades away with no layout jump (it never takes part in the timeline's layout).
struct MobileThreadSkeletonOverlay: View {
    var columnWidth: CGFloat
    @Environment(\.mobileFloatingBottomInset) private var bottomInset
    @State private var shown = false

    var body: some View {
        MobileThreadSkeleton(columnWidth: columnWidth)
            .padding(.top, 4)
            .padding(.bottom, bottomInset + 16)
            .opacity(shown ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(150))
                withAnimation(.easeOut(duration: 0.25)) { shown = true }
            }
    }
}
