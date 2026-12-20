import FondationKit
import Foundation

#if DEBUG
/// E2E hook (MobileSkeletonReveal proof): `-FONDATION_PR_FIXTURE <n>` gives the Pull requests list
/// n made-up rows after 1.6 s of skeleton; with `-FONDATION_PR_FIXTURE_CACHED 1` they are there at
/// once, as from the cache (no animation). Debug builds only.
enum MobilePRFixture {
    static var count: Int? { Int(UserDefaults.standard.string(forKey: "FONDATION_PR_FIXTURE") ?? "").flatMap { $0 > 0 ? $0 : nil } }
    static var cached: Bool { UserDefaults.standard.string(forKey: "FONDATION_PR_FIXTURE_CACHED") == "1" }

    static func list(_ n: Int) -> MobilePullRequestList? {
        let titles = ["Fade the header under the title", "One read-aloud bar, not two", "Bots as a strip of mascots",
                      "Health without the Mac", "Panel header on one line", "Skeleton to rows in place",
                      "Show on Mac for permissions", "Greeting in SF Pro Display", "Swipe back from the list",
                      "Pair a Mac from the failure state"]
        let items: [[String: Any]] = (0..<n).map { i in
            ["project_id": "p1", "project_title": "fondation", "host": "github.com", "repository": "fondation/app",
             "number": 120 - i, "title": titles[i % titles.count], "url": "https://example.invalid/\(i)",
             "author": i % 2 == 0 ? "quentin" : "maya", "head_branch": "feat/\(i)", "base_branch": "main",
             "state": "open", "is_draft": i == 3, "mergeability": "mergeable", "additions": 12 * (i + 1),
             "deletions": 3 * i, "created_at": "2026-12-20T08:00:00Z", "updated_at": "2026-12-20T1\(i % 6):00:00Z",
             "viewer_review_requested": i == 1, "labels": [], "checks_state": i % 3 == 0 ? "success" : "pending"]
        }
        let body: [String: Any] = ["items": items, "errors": [], "gh_available": true, "has_more": false]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        return try? JSONDecoder().decode(MobilePullRequestList.self, from: data)
    }
}
#endif
