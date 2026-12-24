import Foundation
import Testing
@testable import FondationKit

/// Open Pull Request on the Mac takes the pull request of the chosen project (#3).
@MainActor
struct PullRequestLookupTests {
    private func pr(_ number: Int, _ project: String) throws -> AggregatedPullRequest {
        try JSONDecoder().decode(AggregatedPullRequest.self, from: JSONSerialization.data(withJSONObject: [
            "project_id": project, "project_name": project, "number": number, "title": "Title", "state": "OPEN", "is_draft": false,
            "author": "me", "head_ref": "a", "base_ref": "main", "url": "https://github.com/x/\(project)/pull/\(number)",
            "additions": 1, "deletions": 0, "updated_at": "2026-12-23T00:00:00Z",
        ] as [String: Any]))
    }

    @Test func theChosenProjectWinsOverTheSameNumberElsewhere() async throws {
        let a = try pr(12, "a"), b = try pr(12, "b")
        #expect(await PullRequestLookup.find(number: 12, projectId: "b") { _ in [a, b] } == .found(b))
        #expect(await PullRequestLookup.find(number: 12, projectId: nil) { _ in [a, b] } == .found(a))
    }

    @Test func aMergedOneIsFoundInTheFullList() async throws {
        let open = try pr(3, "a"), merged = try pr(12, "a")
        #expect(await PullRequestLookup.find(number: 12, projectId: "a") { $0 == "open" ? [open] : [open, merged] } == .found(merged))
    }

    @Test func nothingFoundAndNothingReadAreNotTheSame() async throws {
        let other = try pr(12, "a")
        #expect(await PullRequestLookup.find(number: 12, projectId: "b") { _ in [other] } == .missing)
        #expect(await PullRequestLookup.find(number: 12, projectId: "b") { _ in throw URLError(.timedOut) } == .unreadable)
    }
}
