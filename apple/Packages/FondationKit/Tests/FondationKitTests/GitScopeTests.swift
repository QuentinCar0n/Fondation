import Foundation
import Testing
@testable import FondationKit

/// Project git routes carry the thread whose worktree they act on (daemon `git_scope.rs`).
struct GitScopeTests {
    private let base = URL(string: "http://127.0.0.1:7433")!

    @Test func threadIdIsAddedAsQueryItem() {
        let url = FondationStoreViewModel.gitURL(baseURL: base, path: "api/projects/prj_1/git/commit", threadId: "thr_76a49973")
        #expect(url.absoluteString == "http://127.0.0.1:7433/api/projects/prj_1/git/commit?thread_id=thr_76a49973")
    }

    @Test func noThreadKeepsTheProjectRoute() {
        let url = FondationStoreViewModel.gitURL(baseURL: base, path: "api/projects/prj_1/git/status", threadId: nil)
        #expect(url.absoluteString == "http://127.0.0.1:7433/api/projects/prj_1/git/status")
        let empty = FondationStoreViewModel.gitURL(baseURL: base, path: "api/projects/prj_1/prs", threadId: "")
        #expect(empty.query == nil)
    }
}
