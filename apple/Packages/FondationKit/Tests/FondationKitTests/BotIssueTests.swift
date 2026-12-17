import Testing
@testable import FondationKit

@Suite struct BotIssueTests {
    @Test func noIssueWhenNotBlocked() {
        #expect(BotIssue.of(status: .working, reason: "screen recording permission missing", allStopped: false) == nil)
        #expect(BotIssue.of(status: .idle, reason: nil, allStopped: false) == nil)
    }

    @Test func readsTheHelperPermissionReasons() {
        let cases: [(String, BotPermission)] = [
            ("screen recording permission missing", .screenRecording),
            ("Screen capture is not allowed", .screenRecording),
            ("accessibility permission missing", .accessibility),
            ("input monitoring permission missing", .inputMonitoring),
        ]
        for (reason, permission) in cases {
            let issue = BotIssue.of(status: .blocked, reason: reason, allStopped: false)
            #expect(issue?.kind == .permission(permission))
            #expect(issue?.title == "\(permission.title) is off")
            #expect(issue?.detail == nil)
        }
    }

    @Test func otherReasonKeepsTheDaemonText() {
        let issue = BotIssue.of(status: .blocked, reason: " Provider key refused ", allStopped: false)
        #expect(issue?.kind == .other)
        #expect(issue?.detail == "Provider key refused")
        #expect(BotIssue.of(status: .blocked, reason: "", allStopped: false)?.detail == nil)
    }

    @Test func globalStopWins() {
        let issue = BotIssue.of(status: .blocked, reason: "accessibility permission missing", allStopped: true)
        #expect(issue?.kind == .allStopped)
    }

    @Test func settingsLinksOpenThePrivacyPanes() {
        #expect(BotPermission.screenRecording.settingsURL?.absoluteString.hasSuffix("Privacy_ScreenCapture") == true)
        #expect(BotPermission.inputMonitoring.settingsURL?.absoluteString.hasSuffix("Privacy_ListenEvent") == true)
        #expect(BotPermission.accessibility.settingsPath == ["System Settings", "Privacy & Security", "Accessibility"])
    }
}
