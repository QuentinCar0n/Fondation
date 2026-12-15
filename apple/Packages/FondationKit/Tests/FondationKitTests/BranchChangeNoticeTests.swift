import Foundation
import Testing
@testable import FondationKit

@Suite struct BranchChangeNoticeTests {
    private func status(_ branch: String?, repo: Bool = true) -> GitStatusInfo {
        GitStatusInfo(isRepo: repo, branch: branch, dirtyFiles: 0, ahead: 0, behind: 0, pushHooks: nil)
    }

    private func refs(_ names: [String]) -> [GitBranchRef] {
        names.map { GitBranchRef(name: $0, isCurrent: false, isRemote: false) }
    }

    private func eval(project: String = "p1", branch: String? = "feature", worktree: String? = nil,
                      status st: GitStatusInfo? = nil, statusProject: String? = "p1",
                      refs r: [String] = ["main", "feature"], refsProject: String? = "p1") -> BranchChangeNotice.Notice? {
        BranchChangeNotice.evaluate(threadProjectId: project, threadBranch: branch, threadWorktreePath: worktree,
                                    status: st, statusProjectId: statusProject,
                                    refs: refs(r), refsProjectId: refsProject)
    }

    @Test func showsOnlyForARealChange() {
        #expect(eval(status: status("main")) == .init(from: "feature", to: "main"))
        #expect(eval(status: status("feature")) == nil)
    }

    @Test func staysHiddenWithoutSafeData() {
        // Chargement : pas de statut, ou statut / branches d'un autre projet.
        #expect(eval(status: nil) == nil)
        #expect(eval(status: status("main"), statusProject: "p2") == nil)
        #expect(eval(status: status("main"), refsProject: nil) == nil)
        // Thread sans branche, chat sans projet, worktree propre.
        #expect(eval(branch: nil, status: status("main")) == nil)
        #expect(eval(branch: "", status: status("main")) == nil)
        #expect(eval(project: Project.noProjectId, status: status("main"), statusProject: Project.noProjectId,
                     refsProject: Project.noProjectId) == nil)
        #expect(eval(worktree: "/tmp/wt", status: status("main")) == nil)
        // Dossier hors git, HEAD détachée.
        #expect(eval(status: status(nil, repo: false)) == nil)
        #expect(eval(status: status(nil)) == nil)
        #expect(eval(status: status("")) == nil)
    }

    @Test func ignoresADefaultBranchThatDoesNotExist() {
        // Ancien démon : "main" noté sur un dépôt en "master" qui n'a jamais eu de "main".
        #expect(eval(branch: "main", status: status("master"), refs: ["master"]) == nil)
        #expect(eval(branch: "main", status: status("master"), refs: ["main", "master"]) == .init(from: "main", to: "master"))
    }

    @Test func dismissalPersistsPerThreadAndPair() throws {
        let suite = "BranchChangeNoticeTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let notice = BranchChangeNotice.Notice(from: "feature", to: "main")
        let store = BranchChangeNotice.DismissalStore(defaults: defaults)
        #expect(!store.isDismissed(threadId: "t1", notice: notice))
        store.dismiss(threadId: "t1", notice: notice)
        // Relu par une nouvelle instance (relance de l'app).
        let again = BranchChangeNotice.DismissalStore(defaults: defaults)
        #expect(again.isDismissed(threadId: "t1", notice: notice))
        #expect(!again.isDismissed(threadId: "t2", notice: notice))
        #expect(!again.isDismissed(threadId: "t1", notice: .init(from: "feature", to: "release")))
    }
}
