import Foundation
import Testing
@testable import FondationKit

/// Support contact, help topics and the summary added to the diagnostics zip.
struct FondationSupportTests {
    @Test func placeholdersAreNotConfigured() {
        #expect(!FondationSupport.isConfigured(email: "support@fondation-support.invalid"))
        #expect(!FondationSupport.isConfigured(url: URL(string: "https://fondation-support.invalid/help")!))
        #expect(FondationSupport.isConfigured(email: "help@example.com"))
        #expect(FondationSupport.isConfigured(url: URL(string: "https://example.com/help")!))
        #expect(!FondationSupport.isConfigured(email: "not-an-address"))
    }

    @Test func mailtoNeedsARealAddressAndEncodesTheBody() throws {
        #expect(FondationSupport.mailtoURL(subject: "s", body: "b", to: "x@y.invalid") == nil)
        let url = try #require(FondationSupport.mailtoURL(subject: "Problem (macOS 1.0)", body: "a+b & c", to: "help@example.com"))
        let s = url.absoluteString
        #expect(s.hasPrefix("mailto:help@example.com?"))
        #expect(s.contains("subject=Problem%20(macOS%201.0)"))
        #expect(s.contains("a%2Bb"))
        #expect(s.contains("%26"))
    }

    @Test func summaryTextAndAttachment() {
        var r = SupportDiagnosticsReport(platform: "macOS", createdAt: Date(timeIntervalSince1970: 0))
        r.add("App", pairs: [("version", "1.2.3"), ("build", nil)])
        r.add("Empty", [])
        let text = r.text
        #expect(text.contains("platform: macOS"))
        #expect(text.contains("## App\nversion: 1.2.3\nbuild: unknown"))
        #expect(text.contains("## Empty\n(empty)"))
        #expect(r.attachment.name == "support-summary.txt")
        #expect(r.attachment.text == text)
    }

    /// The summary goes through the zip's own redaction (DiagnosticsExport, OPS2).
    @Test func summaryIsRedactedByTheSharedRules() {
        var r = SupportDiagnosticsReport(platform: "macOS")
        r.add("Service", ["last error: refused for jane.doe@example.com at /Users/jane/app"])
        let out = DiagnosticsRedaction.redact(r.text, homeDirectory: "/Users/jane", userName: "jane")
        #expect(!out.contains("jane.doe@example.com"))
        #expect(!out.contains("/Users/jane"))
    }

    @Test func daemonAndProviderLines() throws {
        #expect(SupportDiagnosticsReport.daemonLines(connected: false, report: nil, lastError: "refused")
                == ["connected: no", "health report: not available", "last error: refused"])
        #expect(SupportDiagnosticsReport.providerLines([]) == ["none reported"])
        let json = #"{"instanceId":"claude","label":"Claude Code","driverKind":"claude","available":true,"version":"2.1.0","models":[]}"#
        if let p = try? JSONDecoder().decode(ProviderInstanceStatus.self, from: Data(json.utf8)) {
            #expect(SupportDiagnosticsReport.providerLines([p]) == ["Claude Code [claude]: ready, version 2.1.0"])
        }
    }

    @Test func helpTopicsCoverTheDocsPages() {
        let pages = Set(HelpTopics.all.map(\.page))
        #expect(pages == ["getting-started", "pairing", "bots", "shortcuts", "troubleshooting-connection", "privacy"])
        #expect(Set(HelpTopics.all.map(\.id)).count == HelpTopics.all.count)
        for t in HelpTopics.all { #expect(!t.paragraphs.isEmpty) }
    }
}
