import Testing
@testable import FondationKit

struct RepositorySelectionTests {
    private func repos(_ n: Int) -> [ProjectRepository] {
        (1...n).map { ProjectRepository(name: "r\($0)", relativePath: "r\($0)", repositoryPath: "/p/r\($0)") }
    }

    @Test func smallProjectsSelectEverythingByDefault() {
        let s = RepositorySelection.resolve(choices: repos(3), chosen: nil)
        #expect(s.selected.count == 3)
        #expect(s.label == "All repositories")
        #expect(!s.needsChoice)
    }

    @Test func largeProjectsAskForAChoice() {
        let s = RepositorySelection.resolve(choices: repos(9), chosen: nil)
        #expect(s.selected.isEmpty)
        #expect(s.label == "Choose repositories")
        #expect(s.needsChoice)
    }

    @Test func labelsFollowTheChosenCount() {
        let r = repos(3)
        #expect(RepositorySelection.resolve(choices: r, chosen: []).label == "No repositories")
        #expect(RepositorySelection.resolve(choices: r, chosen: ["/p/r2"]).label == "1 repository")
        #expect(RepositorySelection.resolve(choices: r, chosen: ["/p/r1", "/p/r3"]).label == "2 repositories")
        #expect(RepositorySelection.resolve(choices: Array(r.prefix(1)), chosen: nil).label == "1 repository")
    }
}
