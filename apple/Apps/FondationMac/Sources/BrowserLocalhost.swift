import FondationKit
import Network
import SwiftUI

// Browser panel pieces (T3 ThreadRouteView / ThreadPreviewMiniPlayer / collapsible):
// - "Forward localhost:<port>" for a page of a daemon on another machine: a local listener on the same
//   port relays to that machine ("Forwarded to localhost:<port> on this machine. Click to stop.");
//   on the daemon's own computer: "This environment runs on this computer, so localhost:<port> already
//   reaches it."; when the relay cannot reach it: "localhost:<port> runs on another machine, and port
//   forwarding isn't available for it right now.";
// - "Reconnecting preview…" over a stream that dropped after it had drawn;
// - closing the agent's browsers asks first ("Close <n> browsers while the agent is using them?").

/// Relays `127.0.0.1:<port>` to `<host>:<port>` (one listener per forwarded port).
@MainActor
@Observable
final class LocalPortForwards {
    static let shared = LocalPortForwards()
    private(set) var active: [Int: String] = [:]
    @ObservationIgnored private var listeners: [Int: NWListener] = [:]
    private let queue = DispatchQueue(label: "fondation.port-forward")

    func isForwarding(_ port: Int) -> Bool { active[port] != nil }

    /// Starts the relay; returns T3's error text when it cannot.
    func start(port: Int, host: String) async -> String? {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return Self.unavailable(port) }
        // The remote server must answer first, or the forward would only hand out refused connections.
        guard await Self.reachable(host: host, port: nwPort, queue: queue) else { return Self.unavailable(port) }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: nwPort)
        params.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: params) else { return Self.unavailable(port) }
        let target = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let q = queue
        listener.newConnectionHandler = { inbound in
            let outbound = NWConnection(to: target, using: .tcp)
            inbound.start(queue: q)
            outbound.start(queue: q)
            Self.pipe(inbound, outbound)
            Self.pipe(outbound, inbound)
        }
        listener.start(queue: queue)
        listeners[port] = listener
        active[port] = host
        return nil
    }

    func stop(_ port: Int) {
        listeners.removeValue(forKey: port)?.cancel()
        active[port] = nil
    }

    static func unavailable(_ port: Int) -> String {
        "localhost:\(port) runs on another machine, and port forwarding isn't available for it right now."
    }

    static func sameMachine(_ port: Int) -> String {
        "This environment runs on this computer, so localhost:\(port) already reaches it."
    }

    private nonisolated static func pipe(_ from: NWConnection, _ to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, done, error in
            if let data, !data.isEmpty {
                to.send(content: data, completion: .contentProcessed { _ in })
            }
            if done || error != nil {
                to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in to.cancel() })
                from.cancel()
                return
            }
            pipe(from, to)
        }
    }

    private nonisolated static func reachable(host: String, port: NWEndpoint.Port, queue: DispatchQueue) async -> Bool {
        await withCheckedContinuation { cont in
            let c = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
            let once = OnceFlag()
            c.stateUpdateHandler = { st in
                switch st {
                case .ready: if once.take() { c.cancel(); cont.resume(returning: true) }
                case .failed, .cancelled: if once.take() { cont.resume(returning: false) }
                case .waiting: if once.take() { c.cancel(); cont.resume(returning: false) }
                default: break
                }
            }
            c.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 4) { if once.take() { c.cancel(); cont.resume(returning: false) } }
        }
    }
}

/// Resumes a continuation once (state handler and timeout race).
private final class OnceFlag: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    func take() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}

enum BrowserLocalhost {
    /// Port of a `http://localhost:<port>` / `127.0.0.1` page.
    static func port(of url: String) -> Int? {
        guard let u = URL(string: url), let h = u.host?.lowercased(),
              h == "localhost" || h == "127.0.0.1" || h == "::1" || h == "[::1]" else { return nil }
        return u.port ?? (u.scheme == "https" ? 443 : 80)
    }

    static func isLocal(_ base: URL) -> Bool {
        let h = base.host?.lowercased() ?? ""
        return h == "127.0.0.1" || h == "localhost" || h == "::1"
    }
}

/// Address-bar button that forwards a daemon page's localhost port to this Mac.
struct LocalhostForwardButton: View {
    @Environment(\.colorScheme) private var scheme
    let pageURL: String
    let base: URL
    private let forwards = LocalPortForwards.shared
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        if let port = BrowserLocalhost.port(of: pageURL) {
            let on = forwards.isForwarding(port)
            Button { toggle(port) } label: {
                Image(systemName: on ? "point.3.filled.connected.trianglepath.dotted" : "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 13))
                    .foregroundStyle(on ? Color.accentColor : T3.textMuted(scheme))
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .help(on ? "Forwarded to localhost:\(port) on this machine. Click to stop." : "Forward localhost:\(port)")
            .accessibilityLabel(on ? "Forwarded to localhost:\(port) on this machine. Click to stop." : "Forward localhost:\(port)")
            .popover(isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Text(message ?? "").font(.system(size: 12)).padding(12).frame(maxWidth: 280).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func toggle(_ port: Int) {
        if forwards.isForwarding(port) { forwards.stop(port); return }
        guard !BrowserLocalhost.isLocal(base), let host = base.host else {
            message = LocalPortForwards.sameMachine(port)
            return
        }
        busy = true
        Task {
            message = await forwards.start(port: port, host: host)
            busy = false
        }
    }
}

/// "Close agent browsers": closes the daemon tabs the agent drives for this thread, after asking.
struct CloseAgentBrowsersButton: View {
    @Environment(\.colorScheme) private var scheme
    let base: URL
    let tabs: [PreviewTabInfo]
    let onClosed: () -> Void
    @State private var asking = false

    private var question: String {
        tabs.count == 1 ? "Close browser while the agent is using it?" : "Close \(tabs.count) browsers while the agent is using them?"
    }

    var body: some View {
        if !tabs.isEmpty {
            Button { asking = true } label: {
                Image(systemName: "xmark.rectangle").font(.system(size: 13))
                    .foregroundStyle(T3.textMuted(scheme)).frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tabs.count == 1 ? "Close agent browser" : "Close \(tabs.count) agent browsers")
            .accessibilityLabel(tabs.count == 1 ? "Close agent browser" : "Close \(tabs.count) agent browsers")
            .confirmationDialog(question, isPresented: $asking) {
                Button("Close", role: .destructive) { Task { await close() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The agent is actively controlling this browser. Closing it may interrupt the current browser action.")
            }
        }
    }

    private func close() async {
        for t in tabs {
            var r = URLRequest(url: base.appendingPathComponent("api/preview/\(t.tabId)"))
            r.httpMethod = "DELETE"
            _ = try? await DaemonClient.shared.data(for: r)
        }
        onClosed()
    }
}

/// "Reconnecting preview…" over a stream that drew frames, then dropped.
struct ReconnectingPreviewOverlay: View {
    @Environment(\.colorScheme) private var scheme
    let remote: PreviewStreamRemote

    var body: some View {
        if let c = remote.client, c.frame != nil, c.status != .streaming {
            Text("Reconnecting preview…")
                .font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(T3.canvas(scheme).opacity(0.85))
                .allowsHitTesting(false)
                .accessibilityAddTraits(.updatesFrequently)
        }
    }
}
