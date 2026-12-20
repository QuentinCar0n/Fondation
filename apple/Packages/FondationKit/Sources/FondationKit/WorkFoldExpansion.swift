import Observation

/// Open or closed state of each "Working for" / "Worked for" fold, kept outside the row (issue #7).
///
/// While a turn streams, the fold's row can be rebuilt: the timeline cell is reconfigured, the
/// fold's first item moves (a plan or a live row leaves it), the block id changes. A `@State`
/// in the row was lost each time, so a tap on the chevron opened the fold and the next streamed
/// item closed it again: the disclosure looked dead until the turn ended. The state lives here,
/// under the fold's key, and under its run while the run is live, so it survives those rebuilds.
@Observable @MainActor public final class WorkFoldExpansion {
    public static let shared = WorkFoldExpansion()
    private var open: [String: Bool] = [:]

    public init() {}

    /// Key of a fold: its run and its first item, as the timeline block id.
    public nonisolated static func key(runId: String, firstItemId: String?) -> String {
        "\(runId)_\(firstItemId ?? "")"
    }

    /// A running fold also answers to its run: its first item can change while it streams.
    public func isExpanded(runId: String, firstItemId: String?, running: Bool) -> Bool {
        if let v = open[Self.key(runId: runId, firstItemId: firstItemId)] { return v }
        return running ? open[Self.liveKey(runId)] ?? false : false
    }

    public func set(_ expanded: Bool, runId: String, firstItemId: String?, running: Bool) {
        open[Self.key(runId: runId, firstItemId: firstItemId)] = expanded
        if running { open[Self.liveKey(runId)] = expanded }
    }

    private nonisolated static func liveKey(_ runId: String) -> String { "live_\(runId)" }
}
