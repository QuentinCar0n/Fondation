import Foundation
import Testing
@testable import FondationKit

/// [CORE-1] One approval vocabulary: words, scopes and wire values.
@Suite struct ApprovalVerbsTests {
    @Test func allowMeansOnceForEverySubject() {
        #expect(ApprovalVerb.allow.scope(for: .command) == .once)
        #expect(ApprovalVerb.allow.scope(for: .bot) == .once)
        for subject in ApprovalSubject.allCases {
            #expect(ApprovalVerb.notNow.scope(for: subject) == .decline)
            #expect(ApprovalVerb.declineWithNote.scope(for: subject) == .decline)
            #expect(ApprovalVerb.allowOnce.scope(for: subject) == .once)
            #expect(ApprovalVerb.allowSession.scope(for: subject) == .session)
            #expect(ApprovalVerb.alwaysAllowApp.scope(for: subject) == .session)
        }
    }

    @Test func titles() {
        #expect(ApprovalVerb.buttons.map { $0.title() } == ["Not now", "Allow"])
        #expect(ApprovalVerb.allowOnce.title() == "Allow once")
        #expect(ApprovalVerb.allowSession.title() == "Allow for this session")
        #expect(ApprovalVerb.alwaysAllowApp.title(app: "TextEdit") == "Always allow TextEdit")
        #expect(ApprovalVerb.alwaysAllowApp.title(app: " ") == "Always allow this app")
        #expect(ApprovalVerb.declineWithNote.title() == "Decline with a note…")
        #expect(ApprovalWords.header == "Needs your OK")
        // Every verb has a symbol and no title uses the old words.
        for verb in ApprovalVerb.allCases {
            #expect(!verb.systemImage.isEmpty)
            #expect(!["Go", "Approve", "Deny"].contains(verb.title()))
        }
    }

    @Test func moreMenu() {
        #expect(ApprovalVerb.more(for: .command) == [.allowOnce, .allowSession, .declineWithNote])
        #expect(ApprovalVerb.more(for: .bot) == [.allowOnce, .allowSession, .declineWithNote])
        #expect(ApprovalVerb.more(for: .bot, appName: "TextEdit") == [.allowOnce, .allowSession, .alwaysAllowApp, .declineWithNote])
        #expect(ApprovalVerb.more(for: .command, appName: "TextEdit", allowsNote: false) == [.allowOnce, .allowSession])
    }

    @Test func wireValues() {
        #expect(ApprovalScope.allCases.map(\.mode) == ["once", "session", "always", "deny"])
        #expect(ApprovalScope.allCases.map(\.decision) == ["approve_once", "approve_session", "approve_always", "decline"])
        #expect(ApprovalScope.allCases.map(\.childDecision) == ["accept", "acceptForSession", "acceptAlways", "decline"])
        #expect(ApprovalScope(mode: "deny") == .decline)
        #expect(ApprovalScope(mode: "session") == .session)
        #expect(ApprovalScope(mode: "bogus") == nil)
        #expect(ApprovalScope.allCases.map(\.approves) == [true, true, true, false])
    }

    @Test func outcomeAndTrace() {
        #expect(ApprovalWords.outcome(.once) == "Allowed")
        #expect(ApprovalWords.outcome(.session) == "Allowed for this session")
        #expect(ApprovalWords.outcome(.decline) == "Declined")
        #expect(ApprovalWords.outcome(nil) == "Expired")
        #expect(ApprovalWords.trace(.session, action: "git push") == "Allowed for this session · git push")
        #expect(ApprovalWords.trace(.once, action: "  ") == "Allowed")
    }

    @Test func decisionScopeMatchesE2EValue() {
        #expect(ApprovalDecisionValue.approveOnce.scope.decision == "approve_once")
        #expect(ApprovalDecisionValue.approveSession.scope.decision == "approve_session")
        #expect(ApprovalDecisionValue.deny(feedback: "no").scope.decision == "decline")
    }

    @Test func answerKeepsNoteOnlyWhenDeclining() {
        let note = ApprovalAnswer(verb: .declineWithNote, subject: .command, feedback: "  use main  ")
        #expect(note.scope == .decline && note.feedback == "use main")
        #expect(ApprovalAnswer(verb: .declineWithNote, subject: .bot, feedback: "  ").feedback == nil)
        #expect(ApprovalAnswer(verb: .allow, subject: .bot, feedback: "x").feedback == nil)
        #expect(ApprovalAnswer(verb: .allow, subject: .bot).scope == .once)
    }

    /// The Notifications sheet, the bell and system notifications draw their buttons and outcome
    /// lines from AppNoticeAction: the same two words as approval cards.
    @Test func noticeActionsUseApprovalWords() {
        #expect(AppNoticeAction.approve.title == "Allow")
        #expect(AppNoticeAction.deny.title == "Not now")
        for kind in AppNoticeKind.allCases {
            for action in kind.standardActions {
                #expect(!["Go", "Approve", "Deny"].contains(action.title), "\(kind): \(action.title)")
            }
        }
        func resolved(_ outcome: String) -> AppNotice {
            var n = AppNotice(id: "x", kind: .pairingRequest, title: "t", body: "", actions: [.approve, .deny])
            n.state = .resolved
            n.outcome = outcome
            return n
        }
        #expect(resolved(AppNoticeAction.approve.id).outcomeLabel == "Allowed")
        #expect(resolved(AppNoticeAction.deny.id).outcomeLabel == "Declined")
    }

    /// No approval button anywhere in the apps says "Deny" (source scan, so a new screen cannot
    /// bring it back unnoticed).
    @Test func noDenyButtonInAppSources() throws {
        let apple = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let roots = ["Apps", "Packages/FondationKit/Sources", "Tools"].map { apple.appendingPathComponent($0) }
        var offenders: [String] = []
        for root in roots {
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let text = try String(contentsOf: url, encoding: .utf8)
                if text.contains("\"Deny\"") || text.contains("\"Deny…\"") { offenders.append(url.lastPathComponent) }
            }
        }
        #expect(offenders.isEmpty, "\(offenders)")
    }
}
