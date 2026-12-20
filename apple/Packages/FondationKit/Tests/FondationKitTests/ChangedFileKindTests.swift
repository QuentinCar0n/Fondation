import Foundation
import Testing
@testable import FondationKit

@Suite struct ChangedFileKindTests {
    @Test func classifiesChangedFiles() {
        #expect(ChangedFileKind.classify("Cargo.lock") == .generated)
        #expect(ChangedFileKind.classify("web/dist/app.min.js") == .generated)
        #expect(ChangedFileKind.classify("src/__mocks__/api.ts") == .mocks)
        #expect(ChangedFileKind.classify("src/MockClock.ts") == .mocks)
        #expect(ChangedFileKind.classify("src/Mockup.ts") == .code)
        #expect(ChangedFileKind.classify("src/view.test.tsx") == .tests)
        #expect(ChangedFileKind.classify("Tests/FooTests.swift") == .tests)
        #expect(ChangedFileKind.classify("Sources/Latest.swift") == .code)
        #expect(ChangedFileKind.classify("docs/README.md") == .docs)
        #expect(ChangedFileKind.classify("requirements.txt") == .code)
        #expect(ChangedFileKind.isTest("fixtures/data.json"))
    }

    @Test func breakdownSkipsEmptyKinds() {
        let line = ChangedFileKind.breakdownLine([("a.swift", 10, 2), ("a_test.go", 4, 0), ("README.md", 1, 1)])
        #expect(line == "Code +10 −2 · Tests +4 −0 · Docs +1 −1")
        #expect(ChangedFileKind.breakdownLine([]) == nil)
    }
}
