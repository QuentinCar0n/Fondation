import Foundation
import Testing
@testable import FondationKit

/// The composer sends only committed, visible text (nightly E2E 2026-12-19: phantom "The ").
struct ComposerSendTextTests {
    @Test func composerTurnsOffTextTheUserDidNotType() {
        let p = ComposerSendText.composerPolicy
        #expect(p.inlinePredictions == false)
        #expect(p.automaticTextCompletion == false)
        #expect(p.continuousSpellChecking)
        #expect(p.automaticSpellingCorrection)
    }

    @Test func markedTextIsNotSent() {
        // An empty field showing a prediction "The " as marked text: nothing committed.
        #expect(ComposerSendText.committed("The ", markedRange: NSRange(location: 0, length: 4)) == "")
        #expect(ComposerSendText.committed("fix the build", markedRange: NSRange(location: 8, length: 5)) == "fix the ")
        #expect(ComposerSendText.committed("fix", markedRange: nil) == "fix")
        #expect(ComposerSendText.committed("fix", markedRange: NSRange(location: NSNotFound, length: 0)) == "fix")
        #expect(ComposerSendText.committed("fix", markedRange: NSRange(location: 2, length: 9)) == "fix")
    }

    @Test func emptyOrWhitespaceSendsNothing() {
        #expect(!ComposerSendText.hasContent(""))
        #expect(!ComposerSendText.hasContent("  \n\t "))
        #expect(ComposerSendText.hasContent(" The "))
    }
}
