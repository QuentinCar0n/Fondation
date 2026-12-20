import FondationKit
import XCTest
@testable import FondationMobile

/// Plan 2026-12-19-extensions-phases-1-5, task 3.4: the iOS panel surfaces come from the
/// registry; their keys and labels never change (saved panels, `FONDATION_SURFACE`).
@MainActor
final class MobileSurfaceKeysTests: XCTestCase {
    func test_mobileSurfaceKeysAreStable() {
        XCTAssertEqual(MobileSurface.allCases.map(\.key), ["diff", "files", "terminal", "pr", "browser", "devices", "sideChat"])
        XCTAssertEqual(MobileSurface.allCases.map(\.surfaceLabel), ["Diff", "Files", "Terminal", "Pull request", "Browser", "Devices", "Side chat"])
        XCTAssertEqual(MobileSurface.allCases.map(\.icon), [.fileDiff, .files, .squareTerminal, .gitPullRequest, .globe, .smartphone, .messages])
    }

    func test_orderedFollowsTheRegistry() {
        let r = ContributionRegistry()
        XCTAssertEqual(MobileSurface.ordered(advanced: true, registry: r, catalog: nil, platform: .ios),
                       [.diff, .files, .terminal, .browser, .pr, .devices, .sideChat])
        XCTAssertEqual(MobileSurface.ordered(advanced: false, registry: r, catalog: nil, platform: .ios),
                       [.diff, .files, .terminal, .browser])
        XCTAssertEqual(MobileSurface.ordered(advanced: true, registry: r, catalog: nil, platform: .macos), [])
    }
}
