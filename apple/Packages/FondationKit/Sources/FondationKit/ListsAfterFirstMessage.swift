import Foundation

/// The lists and the changes asked for while the first message of a new chat moves (#26). Each answer computes the whole
/// window of the Mac again, and the creation of one chat asked for several: they are read once, when this time is over. The
/// page of the chat never waits, nor does what a person has to answer, in any chat.
struct ListsAfterFirstMessage {
    var time: Duration = .milliseconds(700)
    /// Nil: nothing waits.
    var until: ContinuousClock.Instant?
    var asked = FondationStoreViewModel.PendingRefresh()
    var timer: Task<Void, Never>?
}

@MainActor
extension FondationStoreViewModel {
    /// Takes the lists and the changes out of `p` while the first message moves. The time belongs to no chat: it also ends when
    /// the chat is left, is refused, or waits for the connection.
    func putOffLists(_ p: inout PendingRefresh) {
        guard let until = listsLater.until, ContinuousClock.now < until, !p.now, p.shell || p.diff else { return }
        if p.shell { listsLater.asked.shell = true }
        if p.diff { listsLater.asked.diff = true }
        p.shell = false
        p.diff = false
        guard listsLater.timer == nil else { return }
        listsLater.timer = Task { [weak self] in
            try? await Task.sleep(until: until, clock: .continuous)
            self?.readListsPutOff()
        }
    }

    func readListsPutOff() {
        let asked = listsLater.asked
        listsLater.asked = PendingRefresh()
        listsLater.timer = nil
        listsLater.until = nil
        requestRefresh {
            if asked.shell { $0.shell = true }
            if asked.diff { $0.thread = true; $0.diff = true }
        }
    }

    /// An approval, a question, a failure or a limit: the lists say it at once.
    nonisolated static func eventNeedsThePerson(_ event: [String: Any]) -> Bool {
        if (event["pending_approvals"] as? NSNumber)?.intValue ?? 0 > 0 { return true }
        let kind = (event["run_state"] as? [String: Any])?["kind"] as? String
        return ["awaiting_input", "failed", "paused_usage_limit"].contains(kind)
    }
}
