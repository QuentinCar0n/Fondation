import Foundation

/// The requests of a chat's sub-agents, one at a time above its composer (#12). The one on screen stays
/// until it is answered or withdrawn, whatever comes after it; then the oldest takes its place.
struct ChildRequestQueue: Equatable {
    /// Those that wait, oldest first.
    private(set) var waiting: [ChildRequestEntry] = []
    private(set) var current: ChildRequestEntry?
    /// Answered from here: a list read before the answer arrived does not bring them back.
    private var answered: Set<String> = []
    /// What the person has typed or chosen so far, by request: never carried over to another one, and
    /// still there when a request leaves the list and comes back.
    private var texts: [String: String] = [:]
    private var forms: [String: [String: PendingUserInputDraft]] = [:]

    /// The list of the daemon, as it is now.
    mutating func take(_ list: [ChildRequestEntry]) {
        waiting = list.filter { !answered.contains($0.id) }
        current = waiting.first { $0.id == current?.id } ?? waiting.first
    }

    /// The daemon has the answer to `id`.
    mutating func end(_ id: String) {
        answered.insert(id)
        texts[id] = nil
        forms[id] = nil
        take(waiting)
    }

    /// "1 of 2", or nothing when one request waits.
    var place: String? {
        guard waiting.count > 1, let i = waiting.firstIndex(where: { $0.id == current?.id }) else { return nil }
        return "\(i + 1) of \(waiting.count)"
    }

    subscript(text id: String) -> String {
        get { texts[id] ?? "" }
        set { texts[id] = newValue }
    }

    subscript(form id: String) -> [String: PendingUserInputDraft] {
        get { forms[id] ?? [:] }
        set { forms[id] = newValue }
    }
}
