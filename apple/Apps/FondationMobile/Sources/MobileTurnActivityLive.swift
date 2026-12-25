import ActivityKit
import FondationKit
import FondationWidgetCore
import Foundation

// [IOS-4] What the turn Live Activity says and does beyond its phase: the current step, the open
// approval it can answer (Allow / Not now), an alert when the turn starts needing the user, and
// the bridge behind its Stop, Allow and Not now buttons (FondationTurnIntents.swift).

extension MSTurnActivity {
    /// Minimum time between two updates that only change the step (iOS update budget).
    static let stepUpdateInterval: TimeInterval = 5
    /// Requests from the buttons: short, so nothing waits long.
    static let requestTimeout: TimeInterval = 5

    struct UpdateDecision {
        /// Set when the turn just started needing the user: sound and lights up the activity.
        var config: AlertConfiguration?
    }

    /// Called from the App's `init`, before any intent can run: a button pressed while the app is
    /// not running launches it in the background, with no scene and no view task.
    static func wireBridge() {
        FondationTurnBridge.stop = { tid in try await MSTurnActivity.shared.stopTurn(threadId: tid) }
        FondationTurnBridge.respond = { tid, rid, allow in
            try await MSTurnActivity.shared.respond(threadId: tid, requestId: rid, allow: allow)
        }
    }

    /// Content for a live thread: step from the open page, approval from the page or read once.
    func content(for t: ThreadSummary, startedAt: Date, store: FondationStoreViewModel) -> FondationTurnAttributes.ContentState {
        let items = store.currentPage?.thread.id == t.id ? store.currentPage?.items ?? [] : []
        let line = ThreadStatusLine.of(thread: t, items: items)
        var requestId: String?
        var target: ApprovalExcerpt?
        if line?.kind == .needsApproval {
            if let card = ThreadStatusLine.openApproval(items) {
                requestId = card.kind.requestId
                target = ThreadStatusLine.approvalExcerpt(card)
            } else if let f = fetchedApproval, f.threadId == t.id {
                requestId = f.requestId
                target = f.target
            } else {
                fetchApproval(threadId: t.id, base: store.baseURL)
            }
        } else if fetchedApproval?.threadId == t.id {
            fetchedApproval = nil
        }
        let step = line?.kind == .working ? line?.detail : nil
        return FondationTurnAttributes.ContentState(phase: t.runState.kind, startedAt: startedAt, step: step,
                                                    requestId: requestId, target: target?.text, isWhole: target?.isWhole)
    }

    /// Nil when nothing worth an update changed. A change of step alone waits a few seconds.
    func shouldUpdate(to state: FondationTurnAttributes.ContentState, title: String) -> UpdateDecision? {
        guard let last = lastSent else { return UpdateDecision() }
        let phaseChanged = last.phase != state.phase || last.requestId != state.requestId || last.target != state.target || last.isWhole != state.isWhole
        if !phaseChanged {
            guard last.step != state.step, Date().timeIntervalSince(lastStepUpdate) >= Self.stepUpdateInterval else { return nil }
            lastStepUpdate = .now
            return UpdateDecision()
        }
        let wasNeedsYou = FStatus(turnPhase: last.phase).isNeedsYou
        guard FStatus(turnPhase: state.phase).isNeedsYou, !wasNeedsYou else { return UpdateDecision() }
        let body = state.target.map { "Needs your OK · \($0)" } ?? FStatus.needsYou.label
        let name = title.isEmpty ? "Untitled chat" : title
        return UpdateDecision(config: AlertConfiguration(title: "\(name)", body: "\(body)", sound: .default))
    }

    /// Reads the open approval of a thread that is not on screen, once per wait.
    private func fetchApproval(threadId: String, base: URL) {
        guard approvalFetch == nil else { return }
        approvalFetch = Task { [weak self] in
            let card = await Self.page(base: base, threadId: threadId).flatMap { ThreadStatusLine.openApproval($0.items) }
            guard let self else { return }
            if let card, let rid = card.kind.requestId {
                self.fetchedApproval = (threadId, rid, ThreadStatusLine.approvalExcerpt(card))
            }
            // Leave a pause before another read when the page had no open card yet.
            if card == nil { try? await Task.sleep(for: .seconds(5)) }
            self.approvalFetch = nil
        }
    }

    // MARK: - Buttons

    /// Stop from the activity, tried twice (the tunnel may still be opening after a cold launch).
    func stopTurn(threadId: String) async throws {
        let base = store?.baseURL ?? MobileActiveEnvironment.launchURL()
        let command: [String: Any] = ["type": "cancel_run", "thread_id": threadId, "reason": "user_stop"]
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)) }
            if await Self.dispatch(base: base, command) {
                MobileStopState.shared.request(threadId)
                if let store { await store.refreshShell(); sync(store) }
                return
            }
        }
        throw TurnIntentError.unreachable
    }

    /// Allow or Not now ([CORE-1] verbs) for the request the activity showed. Goes through the
    /// approval outbox ([IOS-3]): kept until the Mac confirms, same idempotency key on each try,
    /// "Already answered" when another device was first, and a quiet result notification.
    func respond(threadId: String, requestId: String, allow: Bool) async throws {
        let verb: ApprovalVerb = allow ? .allow : .notNow
        let summary = lastSent?.requestId == requestId ? lastSent?.target : nil
        let answer = PendingApprovalAnswer(threadId: threadId, requestId: requestId, choice: verb.scope(for: .command),
                                           isBot: false, notificationId: "turn-activity.\(requestId)", noticeKey: nil,
                                           summary: summary ?? "the request", machine: store?.shell?.environment.name ?? "your Mac")
        MobileApprovalOutbox.shared.answer(answer)
        fetchedApproval = nil
        if let store { await store.refreshShell(); sync(store) }
    }

    static func page(base: URL, threadId: String) async -> TimelinePage? {
        var req = URLRequest(url: base.appendingPathComponent("api/threads/\(threadId)"))
        req.timeoutInterval = requestTimeout
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(TimelinePage.self, from: data)
    }

    /// True only on a 2xx from the daemon.
    private static func dispatch(base: URL, _ command: [String: Any]) async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.timeoutInterval = requestTimeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["idempotency_key": "k_\(UUID().uuidString)", "command": command])
        guard let (_, resp) = try? await DaemonClient.shared.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode else { return false }
        return (200..<300).contains(code)
    }
}
