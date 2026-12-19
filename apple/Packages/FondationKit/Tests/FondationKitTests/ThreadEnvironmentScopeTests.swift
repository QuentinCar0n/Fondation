import Testing
@testable import FondationKit

@Suite struct ThreadEnvironmentScopeTests {
    private let here = ThreadEnvironmentScope.Option(id: "env-mac", name: "Studio Mac")

    @Test func allIncludesEveryEnvironment() {
        #expect(ThreadEnvironmentScope.all.includes("env-mac"))
        #expect(ThreadEnvironmentScope.all.includes(nil))
        #expect(ThreadEnvironmentScope.all.label([here]) == "All environments")
    }

    @Test func oneEnvironmentKeepsOnlyItsThreads() {
        let scope = ThreadEnvironmentScope(environmentId: "env-mac")
        #expect(scope.includes("env-mac"))
        #expect(!scope.includes("env-other"))
        #expect(scope.label([here]) == "Studio Mac")
        #expect(!scope.isAll)
    }

    @Test func aChoiceNoLongerOfferedFallsBackToAll() {
        let gone = ThreadEnvironmentScope(environmentId: "env-old")
        #expect(gone.validated([here]) == .all)
        #expect(ThreadEnvironmentScope(environmentId: "env-mac").validated([here]).environmentId == "env-mac")
        #expect(gone.label([here]) == "All environments")
    }
}
