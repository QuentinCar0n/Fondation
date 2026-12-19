import Foundation
import Testing
@testable import FondationKit

/// Extension notices (daemon 02ebcb3a): the live `extension.notice` event, the pending approvals
/// list, Allow / Not now in the approval vocabulary, and a 404 answer shown as expired.
@MainActor
@Suite(.serialized)
struct ExtensionNoticesTests {
    @Test func decodesTheLiveEvent() throws {
        let ev: [String: Any] = ["type": "extension.notice", "extension_id": "dev.fondation.echo",
                                 "source": "approval_request", "message": "Echo wants to ping", "request_id": "r1"]
        let n = try #require(ExtensionNoticeEvent.from(ev))
        #expect(n.extensionId == "dev.fondation.echo")
        #expect(n.kind == .approvalRequest)
        #expect(n.message == "Echo wants to ping")
        #expect(n.requestId == "r1")
        #expect(n.detail == nil)
        // `message` may be left out; an unknown source decodes with no kind.
        let tripped = try #require(ExtensionNoticeEvent.from(["extension_id": "x", "source": "extension_tripped"]))
        #expect(tripped.kind == .extensionTripped && tripped.message.isEmpty)
        #expect(ExtensionNoticeEvent.from(["extension_id": "x", "source": "later"])?.kind == nil)
        #expect(ExtensionNoticeEvent.from(["source": "approval_request"]) == nil)
    }

    @Test func decodesThePendingList() throws {
        let json = #"{"approvals":[{"request_id":"r1","extension_id":"dev.fondation.echo","title":"Ping?","detail":"Once","created_at_ms":1700000000000},{"request_id":"r2","extension_id":"e","title":"T"}]}"#
        let items = try #require(ExtensionApprovalItem.decodeList(Data(json.utf8)))
        #expect(items.count == 2)
        #expect(items[0] == ExtensionApprovalItem(requestId: "r1", extensionId: "dev.fondation.echo", title: "Ping?", detail: "Once", createdAtMs: 1_700_000_000_000))
        #expect(items[1].detail == nil && items[1].createdAtMs == 0)
        #expect(ExtensionApprovalItem.decodeList(Data("{}".utf8)) == nil)
    }

    @Test func approvalUsesTheApprovalWords() {
        let n = ExtensionNotices.approvalNotice(requestId: "r1", extensionName: "Echo", title: "", detail: nil)
        #expect(n.kind == .extensionApproval)
        #expect(n.title == "Echo needs your OK")
        #expect(n.actions.map(\.title) == [ApprovalVerb.notNow.title(), ApprovalVerb.allow.title()])
        #expect(n.actions.map(\.id) == [AppNoticeAction.deny.id, AppNoticeAction.approve.id])
        #expect(!n.actions.contains { ["Approve", "Deny"].contains($0.title) })
        let t = ExtensionNotices.trippedNotice(extensionName: "Echo", extensionId: "e", message: "")
        #expect(t.kind == .extensionStopped && t.actions.isEmpty && t.title == "Echo stopped")
    }

    @Test func a404AnswerShowsTheApprovalAsExpired() async {
        let notices = ExtensionNotices()
        var posted: [(String, Data?)] = []
        notices.send = { req in
            posted.append((req.url!.path, req.httpBody))
            if req.url!.path.hasSuffix("/api/extensions/approvals") {
                let body = #"{"approvals":[{"request_id":"gone1","extension_id":"e","title":"Ping?","created_at_ms":1}]}"#
                return (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            let body = #"{"error":"approval_unknown"}"#
            return (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }
        await notices.reloadPending()
        let id = ExtensionNotices.approvalNoticeId("gone1")
        #expect(NoticeCenter.shared.appBook.notice(id)?.state == .pending)
        await NoticeCenter.shared.perform(AppNoticeAction.approve.id, on: id)
        #expect(posted.last?.0 == "/api/extensions/e/approvals/gone1")
        let body = posted.last?.1.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Bool] }
        #expect(body == ["approved": true])
        #expect(NoticeCenter.shared.appBook.notice(id)?.state == .expired)
        #expect(NoticeCenter.shared.appBook.notice(id)?.outcomeLabel == "Expired")
    }

    @Test func answeredAndResolvedApprovals() async {
        let notices = ExtensionNotices()
        notices.send = { req in (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
        #expect(await notices.answer(extensionId: "e", requestId: "r", approved: false) == .done)
        // Answered on another device: the notice goes, not expired.
        notices.apply(try! #require(ExtensionNoticeEvent.from(["extension_id": "e", "source": "approval_request", "request_id": "elsewhere", "message": "Ping?"])))
        let id = ExtensionNotices.approvalNoticeId("elsewhere")
        #expect(NoticeCenter.shared.appBook.notice(id)?.state == .pending)
        notices.apply(try! #require(ExtensionNoticeEvent.from(["extension_id": "e", "source": "approval_resolved", "request_id": "elsewhere"])))
        #expect(NoticeCenter.shared.appBook.notice(id)?.state == .resolved)
    }
}
