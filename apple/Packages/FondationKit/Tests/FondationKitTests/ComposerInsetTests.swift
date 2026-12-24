@testable import FondationKit
import SwiftUI
import Testing

/// When the conversation moves with the composer, and when it is put in place at once (#25).
@Suite struct ComposerInsetTests {
    private func inset(_ height: CGFloat, files: Int, draft: String? = "A") -> ComposerInset {
        ComposerInset(height: height, draft: draft, files: files)
    }

    @Test func aFileThatComesOrGoesMovesTheConversation() {
        #expect(inset(212, files: 1).motion(after: inset(132, files: 0), reduceMotion: false) == FMotion.spring)
        #expect(inset(132, files: 0).motion(after: inset(212, files: 3), reduceMotion: false) == FMotion.spring)
    }

    @Test func aTypedLineIsPutInPlaceAtOnce() {
        #expect(inset(152, files: 0).motion(after: inset(132, files: 0), reduceMotion: false) == nil)
        #expect(inset(232, files: 1).motion(after: inset(212, files: 1), reduceMotion: false) == nil)
    }

    @Test func anotherChatIsPutInPlaceAtOnce() {
        #expect(inset(212, files: 1, draft: "B").motion(after: inset(132, files: 0), reduceMotion: false) == nil)
        #expect(inset(132, files: 0).motion(after: inset(212, files: 1, draft: nil), reduceMotion: false) == nil)
    }

    @Test func reduceMotionMovesNothing() {
        #expect(inset(212, files: 1).motion(after: inset(132, files: 0), reduceMotion: true) == nil)
    }
}
