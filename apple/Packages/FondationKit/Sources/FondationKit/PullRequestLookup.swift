import Foundation

/// The pull request a shortcut or a link names by its number: the open ones first, then all of them. Two
/// projects can hold the same number, so a chosen project always wins (#3).
public enum PullRequestLookup {
    public enum Result: Equatable, Sendable {
        case found(AggregatedPullRequest)
        case missing
        /// No list could be read.
        case unreadable
    }

    /// Rows read per list, as on iPhone (MobileThreadPRLinks).
    public static let limit = 100

    @MainActor
    public static func find(number: UInt64, projectId: String?, list: (String) async throws -> [AggregatedPullRequest]) async -> Result {
        var read = false
        for state in ["open", "all"] {
            guard let items = try? await list(state) else { continue }
            read = true
            if let pr = items.first(where: { $0.pr.number == number && (projectId == nil || $0.projectId == projectId) }) { return .found(pr) }
        }
        return read ? .missing : .unreadable
    }
}
