#if os(macOS)
import AppKit
import Testing
@testable import FondationKit

/// The Mac composer keeps the last dictated words in view, wherever the focus and the draft were (#20).
@MainActor
@Suite(.serialized)
struct DictationAutoScrollTests {
    @MainActor private final class Page {
        let window: NSWindow
        let composer: NSTextField
        let answer: NSTextView
        let cardField: NSTextField

        init() {
            _ = NSApplication.shared
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            answer = NSTextView(frame: NSRect(x: 0, y: 400, width: 500, height: 100))
            answer.isEditable = false
            answer.isSelectable = true
            answer.string = "An answer someone clicked"
            cardField = Page.field(NSRect(x: 0, y: 200, width: 500, height: 40))
            composer = Page.field(NSRect(x: 0, y: 20, width: 500, height: 80))
            composer.setAccessibilityLabel("Message Claude")
            // The card is drawn behind the composer: it comes first in the views.
            for v in [answer, cardField, composer] { window.contentView?.addSubview(v) }
        }

        private static func field(_ frame: NSRect) -> NSTextField {
            let f = NSTextField(frame: frame)
            f.isEditable = true
            f.cell?.wraps = true
            f.cell?.isScrollable = false
            f.cell?.usesSingleLineMode = false
            f.font = .systemFont(ofSize: 15)
            return f
        }

        /// Points of the text under the lower edge of the composer.
        var hidden: CGFloat {
            guard let editor = composer.currentEditor(), let clip = editor.superview as? NSClipView else { return .infinity }
            return editor.frame.maxY - clip.documentVisibleRect.maxY
        }

        func dictate(_ lines: Int) async throws {
            let text = (1...lines).map { "Line \($0)" }.joined(separator: "\n")
            let before = height
            DictationAutoScroll.follow { composer.stringValue = text }
            // The editor grows, then glides to its end: both wait for the main actor, which other tests keep busy
            // for seconds. So the limit counts turns of the main actor, not time.
            for _ in 0..<500 where height <= before || hidden >= 5 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(height > before, "the new lines are in the editor")
        }

        private var height: CGFloat { composer.currentEditor()?.frame.maxY ?? 0 }
    }

    @Test func theFirstKeyAfterAnOpeningKeepsTheDraft() throws {
        let p = Page()
        p.composer.stringValue = "Words of yesterday"
        p.window.makeFirstResponder(p.composer) // what a window does when it opens
        let editor = try #require(p.composer.currentEditor() as? NSTextView)
        #expect(editor.selectedRange().length == 18, "AppKit selects the whole draft")
        #expect(DictationAutoScroll.keepOpenedDraft(in: p.window))
        editor.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(editor.string == "Words of yesterday!")
    }

    @Test func aCaretThatThePersonPlacedStaysWhereItIs() throws {
        let p = Page()
        p.composer.stringValue = "Words of yesterday"
        p.window.makeFirstResponder(p.composer)
        let editor = try #require(p.composer.currentEditor())
        editor.selectedRange = NSRange(location: 5, length: 3)
        #expect(DictationAutoScroll.keepOpenedDraft(in: p.window))
        #expect(editor.selectedRange == NSRange(location: 5, length: 3))
    }

    @Test func anEmptyComposerIsNotDoneYet() {
        let p = Page()
        p.window.makeFirstResponder(p.composer)
        #expect(!DictationAutoScroll.keepOpenedDraft(in: p.window)) // its draft can still arrive
    }

    @Test func aClickInAnAnswerDoesNotStopTheFollow() async throws {
        let p = Page()
        p.window.makeFirstResponder(p.answer)
        DictationAutoScroll.begin(in: p.window)
        #expect(p.composer.currentEditor() != nil)
        try await p.dictate(20)
        #expect(p.hidden < 5)
    }

    @Test func aLongDraftScrolledUpIsFollowedFromTheFirstWords() async throws {
        let p = Page()
        p.composer.stringValue = (1...20).map { "Draft \($0)" }.joined(separator: "\n")
        p.window.makeFirstResponder(p.composer)
        let clip = try #require(p.composer.currentEditor()?.superview as? NSClipView)
        clip.setBoundsOrigin(.zero)
        #expect(p.hidden > 50)
        DictationAutoScroll.begin(in: p.window)
        try await p.dictate(24)
        #expect(p.hidden < 5)
    }

    @Test func theComposerIsTakenBeforeTheFieldOfACard() {
        let p = Page()
        DictationAutoScroll.begin(in: p.window)
        #expect(p.composer.currentEditor() != nil)
        #expect(p.cardField.currentEditor() == nil)
    }

    @Test func aFieldBeingWrittenKeepsTheFocus() {
        let p = Page()
        p.cardField.cell?.usesSingleLineMode = true // a search or a name
        p.window.makeFirstResponder(p.cardField)
        DictationAutoScroll.begin(in: p.window)
        #expect(p.cardField.currentEditor() != nil)
    }

    /// Esc is for the take only where it writes: not in the field of a card, nor in an answer (#18).
    @Test func onlyTheComposerOfTheTakeCountsAsEdited() {
        let p = Page()
        p.window.makeFirstResponder(p.composer)
        DictationAutoScroll.begin(in: p.window)
        #expect(DictationAutoScroll.isEdited(in: p.window))
        p.window.makeFirstResponder(p.cardField)
        #expect(!DictationAutoScroll.isEdited(in: p.window))
        p.window.makeFirstResponder(p.answer)
        #expect(!DictationAutoScroll.isEdited(in: p.window))
        let other = Page() // another window
        other.window.makeFirstResponder(other.cardField)
        #expect(!DictationAutoScroll.isEdited(in: other.window))
    }
}
#endif
