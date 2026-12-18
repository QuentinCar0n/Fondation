import XCTest

// Support matrix (docs/release/support-matrix.md): the first screens at the largest accessibility
// text size, audited by XCUITest (`performAccessibilityAudit`, iOS 17+): labels for VoiceOver,
// contrast, hit regions, clipped and truncated text at large Dynamic Type.
//
// Run by `.github/workflows/compat-matrix.yml` (job "iOS UI: Dynamic Type and accessibility"):
//   xcodebuild test -scheme FondationMobile -only-testing:FondationMobileUITests/AccessibilityAuditTests
// No daemon is needed: the app opens on its first-run and pairing screens.

final class AccessibilityAuditTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    private func launch(textSize: String) -> XCUIApplication {
        let app = XCUIApplication()
        // UIKit reads the content size category from the argument domain at launch.
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", textSize]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
        // Let the first screen settle (onboarding animation, connection attempt).
        _ = app.staticTexts.firstMatch.waitForExistence(timeout: 15)
        return app
    }

    /// The default text size: the full audit.
    @MainActor
    func testFirstScreenAuditAtDefaultTextSize() throws {
        let app = launch(textSize: "UICTContentSizeCategoryL")
        try app.performAccessibilityAudit()
    }

    /// The largest accessibility size: every audit, text clipping included. Contrast is audited
    /// at the default size above (it does not change with the text size).
    @MainActor
    func testFirstScreenAuditAtLargestDynamicType() throws {
        let app = launch(textSize: "UICTContentSizeCategoryAccessibilityXXXL")
        try app.performAccessibilityAudit(for: .all.subtracting(.contrast))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "first-screen-AX5"
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Every element VoiceOver reaches on the first screen has a label.
    @MainActor
    func testFirstScreenElementsHaveLabels() {
        let app = launch(textSize: "UICTContentSizeCategoryL")
        let unlabeled = app.buttons.allElementsBoundByIndex
            .filter { $0.isHittable && $0.label.trimmingCharacters(in: .whitespaces).isEmpty }
            .map(\.identifier)
        XCTAssertTrue(unlabeled.isEmpty, "buttons without a VoiceOver label: \(unlabeled)")
    }
}
