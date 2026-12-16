import ActivityKit
import FondationKit
import FondationWidgetCore
import Foundation

// Local Live Activity of the turn running on the connected machine (T3 "Send activity to
// mobile notifications and Live Activities"). T3 updates it by push through T3 Connect; here the
// app follows the threads it already receives over the tunnel or the LAN direct path, so it
// needs no APNs key and no relay. While the app is suspended the activity keeps its last state
// and its timer; it catches up as soon as the app runs again.

@MainActor
final class MSTurnActivity {
    static let shared = MSTurnActivity()
    static let enabledKey = "fondation.mobile.liveActivities"

    private var current: Activity<FondationTurnAttributes>?
    private var threadID: String?
    private var lastPhase: String?
    private var task: Task<Void, Never>?

    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    /// True when the system lets this app show Live Activities.
    static var available: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    func start(_ store: FondationStoreViewModel) {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                self?.sync(store)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private static let live: Set<String> = ["starting", "running", "awaiting_input", "awaiting_approval", "compacting"]

    func sync(_ store: FondationStoreViewModel) {
        guard Self.enabled, Self.available, let threads = store.shell?.activeThreads else {
            if !Self.enabled { endCurrent(phase: "completed", startedAt: .now) }
            return
        }
        // [bots] A bot's turn has its own activity (MobileBotActivity), with the bot's name and Stop.
        let botHomes = Set(store.bots.map(\.homeThreadId))
        let running = threads.filter { Self.live.contains($0.runState.kind) && !botHomes.contains($0.id) }
            .max { ($0.runState.startedAtMs ?? 0) < ($1.runState.startedAtMs ?? 0) }
        if let t = running {
            let started = t.runState.startedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? .now
            let state = FondationTurnAttributes.ContentState(phase: t.runState.kind, startedAt: started)
            if let a = current, threadID == t.id {
                guard lastPhase != t.runState.kind else { return }
                lastPhase = t.runState.kind
                let id = a.id, content = ActivityContent(state: state, staleDate: .now.addingTimeInterval(30 * 60))
                Task.detached { await Self.find(id)?.update(content) }
                return
            }
            endCurrent(phase: threads.first { $0.id == threadID }?.runState.kind ?? "completed", startedAt: started)
            let attrs = FondationTurnAttributes(threadID: t.id, threadTitle: t.title.isEmpty ? "Untitled thread" : t.title,
                                                environment: msHostLabel(store))
            do {
                current = try Activity.request(attributes: attrs, content: ActivityContent(state: state, staleDate: .now.addingTimeInterval(30 * 60)))
                threadID = t.id
                lastPhase = t.runState.kind
            } catch {
                AccountRelayTunnel.appendDiagnostic("[live-activity] request failed: \(error.localizedDescription)")
            }
        } else if let tid = threadID {
            let kind = threads.first { $0.id == tid }?.runState.kind ?? "completed"
            endCurrent(phase: kind, startedAt: .now)
        }
    }

    private func endCurrent(phase: String, startedAt: Date) {
        guard let a = current else { return }
        current = nil
        threadID = nil
        lastPhase = nil
        let final = FondationTurnAttributes.ContentState(phase: FondationTurnText.isFinal(phase) ? phase : "completed", startedAt: startedAt)
        let id = a.id, content = ActivityContent(state: final, staleDate: nil)
        Task.detached { await Self.find(id)?.end(content, dismissalPolicy: .after(.now.addingTimeInterval(5 * 60))) }
    }

    /// Activity is not Sendable: each task looks it up by id instead of capturing it.
    nonisolated private static func find(_ id: String) -> Activity<FondationTurnAttributes>? {
        Activity<FondationTurnAttributes>.activities.first { $0.id == id }
    }
}
