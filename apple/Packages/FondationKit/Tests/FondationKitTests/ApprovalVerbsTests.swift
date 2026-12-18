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
        #expect(ApprovalScope.allCases.map(\.mode) == ["once", "session", "deny"])
        #expect(ApprovalScope.allCases.map(\.decision) == ["approve_once", "approve_session", "decline"])
        #expect(ApprovalScope.allCases.map(\.childDecision) == ["accept", "acceptForSession", "decline"])
        #expect(ApprovalScope(mode: "deny") == .decline)
        #expect(ApprovalScope(mode: "session") == .session)
        #expect(ApprovalScope(mode: "bogus") == nil)
        #expect(ApprovalScope.allCases.map(\.approves) == [true, true, false])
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

}
