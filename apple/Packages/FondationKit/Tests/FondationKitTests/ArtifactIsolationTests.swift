import Foundation
import Testing
@testable import FondationKit

/// The page of an artifact is untrusted: what it may open, and the one message it may send.
struct ArtifactIsolationTests {
    private func decide(_ s: String, first: Bool = false, link: Bool = false, main: Bool = true, download: Bool = false) -> ArtifactNavigation.Decision {
        ArtifactNavigation.decide(URL(string: s), first: first, link: link, mainFrame: main, download: download)
    }

    @Test func onlyTheFirstLoadAndAnchorsNavigate() {
        #expect(decide("about:blank", first: true) == .allow)
        #expect(decide("about:blank") == .cancel) // location.reload() would leave an empty page
        #expect(decide("https://example.com", first: true) == .cancel)
        #expect(decide("about:blank#runs", link: true) == .allow)
        #expect(decide("about:blank#runs") == .allow)
        #expect(decide("about:srcdoc", main: false) == .cancel)
    }

    @Test func aScriptCannotLeaveThePage() {
        for s in ["https://evil.example/?d=secret", "http://127.0.0.1:47800/api/shell", "file:///etc/passwd", "data:text/html,x",
                  "javascript:alert(1)", "fondation://thread/thr_1", "tel:123"] {
            #expect(decide(s) == .cancel, "\(s)")
        }
        #expect(ArtifactNavigation.decide(nil, first: true, link: true, mainFrame: true, download: false) == .cancel)
    }

    @Test func aTappedLinkAsksFirst() {
        let web = URL(string: "https://ci.example.com/runs/4?x=1")!
        #expect(decide(web.absoluteString, link: true) == .ask(web))
        #expect(ArtifactNavigation.question(web) == "Open ci.example.com?")
        let mail = URL(string: "mailto:team@example.com")!
        #expect(decide(mail.absoluteString, link: true) == .ask(mail))
        #expect(ArtifactNavigation.question(mail) == "Write to team@example.com?")
        for s in ["file:///etc/passwd", "fondation://thread/thr_1", "data:text/html,x", "tel:123", "sms:123", "https://"] {
            #expect(decide(s, link: true) == .cancel, "\(s)")
        }
        #expect(decide(web.absoluteString, link: true, main: false) == .cancel)
        #expect(decide(web.absoluteString, link: true, download: true) == .cancel)
    }

    @Test func aFormBecomesADraft() throws {
        let d = try #require(ArtifactFormDraft(["type": "form", "name": "trip", "values": ["nights": "2", "city": " Lisbon ", "hotel": "on",
                                                                                          "days": ["Mon", "Tue"], "empty": ""]]))
        #expect(d.text == "City: Lisbon\nDays: Mon, Tue\nHotel: yes\nNights: 2")
    }

    @Test func nothingElsePassesTheHandler() {
        #expect(ArtifactFormDraft("form") == nil)
        #expect(ArtifactFormDraft(["type": "open", "values": ["a": "b"]]) == nil)
        #expect(ArtifactFormDraft(["type": "form"]) == nil)
        #expect(ArtifactFormDraft(["type": "form", "values": [String: String]()]) == nil)
        #expect(ArtifactFormDraft(["type": "form", "values": ["a": 1, "b": ["c": "d"]]]) == nil)
        let many = Dictionary(uniqueKeysWithValues: (0...ArtifactFormDraft.maxFields).map { ("k\($0)", "v") })
        #expect(ArtifactFormDraft(["type": "form", "values": many]) == nil)
        let long = ArtifactFormDraft(["type": "form", "values": ["a": String(repeating: "x", count: 1_000_000)]])
        #expect((long?.text.count ?? 0) <= ArtifactFormDraft.maxValue + 3)
    }

    @Test func newAnswersReplaceTheLastOnesAndKeepWhatWasTyped() throws {
        let one = try #require(ArtifactFormDraft(["type": "form", "values": ["city": "Lisbon"]]))
        let two = try #require(ArtifactFormDraft(["type": "form", "values": ["city": "Porto"]]))
        #expect(one.merged(into: "", replacing: nil) == "City: Lisbon")
        #expect(two.merged(into: "City: Lisbon", replacing: one) == "City: Porto")
        #expect(two.merged(into: "Cheap please\n\nCity: Lisbon", replacing: one) == "Cheap please\n\nCity: Porto")
        #expect(two.merged(into: "Edited", replacing: one) == "Edited\n\nCity: Porto")
    }
}
