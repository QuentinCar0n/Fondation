import Observation

/// Open or closed state of each "Working for" / "Worked for" fold, kept outside the row (issue #7).
///
/// While a turn streams, the fold's row can be rebuilt: the timeline cell is reconfigured, the
/// fold's first item moves (a plan or a live row leaves it), the block id changes. A `@State`
/// in the row was lost each time, so a tap on the chevron opened the fold and the next streamed
/// item closed it again: the disclosure looked dead until the turn ended. The state lives here,
/// under the steps the fold had when it was tapped: whatever leaves or joins it, it keeps its state,
/// and the other folds of the turn keep theirs.
@Observable @MainActor public final class WorkFoldExpansion {
    public static let shared = WorkFoldExpansion()
    /// Run, then step: what the reader last chose for the fold that holds this step.
    private var steps: [String: [String: Bool]] = [:]
    private var activity: [String: Bool] = [:]

    public init() {}

    public func isExpanded(_ items: [TurnItem], running: Bool) -> Bool {
        guard let runId = items.first?.runId else { return false }
        if let known = steps[runId] {
            for item in items { if let v = known[item.id] { return v } }
        }
        return running ? false : isActivityOpen(runId: runId)
    }

    /// `waiting`: in Simple mode, the turn stopped for an answer of the reader and goes on after it. Its
    /// folds then show again as the activity row says, so that row keeps what the reader chose here.
    public func set(_ expanded: Bool, _ items: [TurnItem], waiting: Bool = false) {
        guard let runId = items.first?.runId else { return }
        if waiting { activity[runId] = expanded }
        for item in items { steps[runId, default: [:]][item.id] = expanded }
    }

    /// Simple mode: the working row opened the steps of this turn. It holds while steps arrive, and
    /// the turn's folds stay open once it ends, so the text being read does not vanish.
    public func isActivityOpen(runId: String?) -> Bool {
        runId.flatMap { activity[$0] } ?? false
    }

    /// The row opens and closes all the steps of its turn: it goes over what was chosen fold by fold.
    public func setActivityOpen(_ expanded: Bool, runId: String?) {
        guard let runId else { return }
        activity[runId] = expanded
        steps[runId] = nil
    }
}

public extension RunStateDTO {
    /// The run that stopped for an answer of the reader (an approval, a question).
    var waitingRunId: String? { isAwaitingInput ? runId : nil }
}
