import ActivityKit
import FondationKit
import FondationWidgetCore
import Foundation
import UIKit

// Local Live Activity of the turn running on the connected machine (T3 "Send activity to
// mobile notifications and Live Activities"). T3 updates it by push through T3 Connect; here the
// app follows the threads it already receives over the tunnel or the LAN direct path, so it
// needs no APNs key and no relay. While the app is suspended the activity keeps its last state
// and its timer; it catches up as soon as the app runs again. [push] With push to mobile on, the
// activity also has a push token (account service push.go): the machine moves it to "Needs your
// answer" and ends it while the app is closed (daemon mobile_push.rs).

@MainActor
final class MSTurnActivity {
    static let shared = MSTurnActivity()
    static let enabledKey = "fondation.mobile.liveActivities"

    private var current: Activity<FondationTurnAttributes>?
    private var threadID: String?
    /// Last content sent to the activity (phase, step, bound approval).
    var lastSent: FondationTurnAttributes.ContentState?
    var lastStepUpdate = Date.distantPast
    /// [IOS-4] Open approval of a thread that is not the open one, read from its page.
    var fetchedApproval: (threadId: String, requestId: String, target: String?)?
    var approvalFetch: Task<Void, Never>?
    weak var store: FondationStoreViewModel?
    private var task: Task<Void, Never>?
    /// [push] Follows the activity's push token and registers it with the account.
    private var tokenTask: Task<Void, Never>?

    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    /// True when the system lets this app show Live Activities.
    static var available: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    func start(_ store: FondationStoreViewModel) {
        self.store = store
        task?.cancel()
        // Activities left by an earlier launch (app killed mid-turn) are not tracked here, so
        // they would never update again and go stale on the Lock Screen and in the Dynamic
        // Island. End them now; a turn still running gets a fresh activity on the next sync.
        let tracked = current?.id
        let orphans = Activity<FondationTurnAttributes>.activities.map(\.id).filter { $0 != tracked }
        if !orphans.isEmpty {
            Task.detached {
                for id in orphans {
                    await Self.find(id)?.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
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
            let state = content(for: t, startedAt: started, store: store)
            if let a = current, threadID == t.id {
                guard let alert = shouldUpdate(to: state, title: t.title) else { return }
                lastSent = state
                let id = a.id, content = ActivityContent(state: state, staleDate: .now.addingTimeInterval(30 * 60))
                Task.detached { await Self.find(id)?.update(content, alertConfiguration: alert.config) }
                return
            }
            // Activity.request fails outside the foreground ("Target is not foreground"): the next
            // observation after the app comes back starts it.
            guard UIApplication.shared.applicationState != .background else { return }
            endCurrent(phase: threads.first { $0.id == threadID }?.runState.kind ?? "completed", startedAt: started)
            let attrs = FondationTurnAttributes(threadID: t.id, threadTitle: t.title.isEmpty ? "Untitled thread" : t.title,
                                                environment: msHostLabel(store))
            do {
                let content = ActivityContent(state: state, staleDate: .now.addingTimeInterval(30 * 60))
                // [push] With push to mobile, the machine moves the activity while the app is closed.
                if MSPush.shared.reachable, let a = try? Activity.request(attributes: attrs, content: content, pushType: .token) {
                    current = a
                    followPushToken(a, threadID: t.id)
                } else {
                    current = try Activity.request(attributes: attrs, content: content)
                }
                threadID = t.id
                lastSent = state
            } catch {
                AccountRelayTunnel.appendDiagnostic("[live-activity] request failed: \(FondationErrorText.describe(error))")
            }
        } else if let tid = threadID {
            let kind = threads.first { $0.id == tid }?.runState.kind ?? "completed"
            endCurrent(phase: kind, startedAt: .now)
        }
    }

    private func followPushToken(_ a: Activity<FondationTurnAttributes>, threadID: String) {
        tokenTask?.cancel()
        let sandbox = APSEnvironment.currentIsSandbox
        let updates = a.pushTokenUpdates
        tokenTask = Task {
            for await token in updates {
                let account = await AccountStore.loadShared()
                _ = await account.registerActivityToken(threadID: threadID, hex: PushToken.hex(token), sandbox: sandbox)
            }
        }
    }

    private func endCurrent(phase: String, startedAt: Date) {
        guard let a = current else { return }
        if tokenTask != nil, let tid = threadID {
            tokenTask?.cancel()
            tokenTask = nil
            Task {
                let account = await AccountStore.loadShared()
                _ = await account.registerActivityToken(threadID: tid, hex: nil, sandbox: APSEnvironment.currentIsSandbox)
            }
        }
        current = nil
        threadID = nil
        lastSent = nil
        fetchedApproval = nil
        let final = FondationTurnAttributes.ContentState(phase: FondationTurnText.isFinal(phase) ? phase : "completed", startedAt: startedAt)
        let id = a.id, content = ActivityContent(state: final, staleDate: nil)
        Task.detached { await Self.find(id)?.end(content, dismissalPolicy: .after(.now.addingTimeInterval(5 * 60))) }
    }

    /// Activity is not Sendable: each task looks it up by id instead of capturing it.
    nonisolated private static func find(_ id: String) -> Activity<FondationTurnAttributes>? {
        Activity<FondationTurnAttributes>.activities.first { $0.id == id }
    }
}
