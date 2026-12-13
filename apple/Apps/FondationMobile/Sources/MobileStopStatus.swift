import SwiftUI
import FondationKit

/// Demandes d'arrêt en cours (bouton Stop), partagées entre le composer et la pilule d'état.
@MainActor
@Observable
final class MobileStopState {
    static let shared = MobileStopState()
    var requestedAt: [String: Date] = [:]
    var forceStopping: Set<String> = []
    /// Threads whose stopped turn still has a live agent process (`GET /api/shell/agent-alive`).
    var aliveAfterStop: Set<String> = []
    func request(_ threadId: String) { requestedAt[threadId] = Date(); aliveAfterStop.insert(threadId) }

    /// Polls the daemon while a Stop is pending: the run shows cancelled at once, but an agent that
    /// ignores SIGTERM keeps its process, which is what T3 calls "Not responding to Stop".
    func watch(_ threadId: String, baseURL: URL) async {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/shell/agent-alive"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "thread_id", value: threadId)]
        guard let url = comps?.url else { return }
        while requestedAt[threadId] != nil, !Task.isCancelled {
            if let (data, _) = try? await URLSession.shared.data(from: url),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let alive = obj["alive"] as? Bool {
                if alive { aliveAfterStop.insert(threadId) } else { aliveAfterStop.remove(threadId); requestedAt[threadId] = nil }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

/// Pilule flottante de l'app iOS T3 (floating-working-control.tsx, statut "stop") :
/// "Stopping…" avec indicateur d'activité, puis sans réponse 8 s après Stop
/// "Not responding to Stop" (triangle d'alerte) et l'action "Force stop" / "Force stopping...",
/// confirmée par "Force stop the agent?".
struct MobileStopPill: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let thread: ThreadSummary
    @State private var stop = MobileStopState.shared
    @State private var confirm = false
    @State private var outcomeAlert: (title: String, message: String?)?

    private static var forced: Bool { ProcessInfo.processInfo.environment["FONDATION_STOP_UNRESPONSIVE"] == "1" }

    var body: some View {
        VStack(spacing: 0) {
        if let at = stop.requestedAt[thread.id], thread.runState.isWorking || stop.aliveAfterStop.contains(thread.id) || Self.forced {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let unresponsive = ctx.date.timeIntervalSince(at) > 8
                let busy = stop.forceStopping.contains(thread.id)
                HStack(spacing: 8) {
                    if unresponsive {
                        Image(systemName: "exclamationmark.triangle").font(.system(size: 13)).foregroundStyle(FondationPalette.amber)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(unresponsive ? "Not responding to Stop" : "Stopping…")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
                    if unresponsive {
                        Button { confirm = true } label: {
                            Text(busy ? "Force stopping..." : "Force stop")
                                .font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fg(scheme))
                                .padding(.horizontal, 10).frame(height: 28)
                                .background(T3.pill(scheme), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                        .accessibilityLabel("Force stop the agent")
                    }
                }
                .padding(.horizontal, 14).frame(height: 44)
                .background(.regularMaterial, in: Capsule())
                .accessibilityElement(children: .contain)
            }
            .confirmationDialog("Force stop the agent?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Force stop", role: .destructive) { forceStop() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("It has not answered Stop. Force stop ends the turn and kills the agent's processes, unless other working threads share them.")
            }
        }
        }
        .alert(outcomeAlert?.title ?? "", isPresented: Binding(get: { outcomeAlert != nil }, set: { if !$0 { outcomeAlert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            if let m = outcomeAlert?.message { Text(m) }
        }
        .task(id: stop.requestedAt[thread.id]) {
            if stop.requestedAt[thread.id] != nil { await stop.watch(thread.id, baseURL: store.baseURL) }
        }
    }

    private func forceStop() {
        let tid = thread.id
        stop.forceStopping.insert(tid)
        Task {
            let result = await store.forceStopOutcome(threadId: tid)
            // [ios-threads] T3 ThreadDetailScreen: alert after force stop, by outcome.
            if result == nil { outcomeAlert = ("Could not force stop the agent", nil) }
            else if let a = result?.alert { outcomeAlert = a }
            stop.forceStopping.remove(tid)
            stop.requestedAt[tid] = nil
            stop.aliveAfterStop.remove(tid)
        }
    }
}
