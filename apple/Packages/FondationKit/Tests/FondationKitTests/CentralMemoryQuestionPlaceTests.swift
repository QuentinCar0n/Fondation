#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import FondationKit

@MainActor @Suite struct CentralMemoryQuestionPlaceTests {
    private final class Page: NSView {
        override var isFlipped: Bool { true }
    }

    /// The first row on screen, one in the middle, the last one: each question has its room in the list.
    @Test(arguments: [505, 900, 1290] as [CGFloat]) func theListGivesTheQuestionItsRoom(row: CGFloat) {
        let list = NSScrollView(frame: CGRect(x: 0, y: 0, width: 600, height: 830))
        let page = Page(frame: CGRect(x: 0, y: 0, width: 600, height: 3000))
        list.documentView = page
        list.contentView.scroll(to: CGPoint(x: 0, y: 500))
        let menu = NSView(frame: CGRect(x: 550, y: row, width: 28, height: 28))
        page.addSubview(menu)
        let place = CentralMemoryQuestionPlace()
        place.view = menu
        place.makeRoom()
        let shown = list.contentView.documentVisibleRect
        #expect(shown.minY <= menu.frame.midY - CentralMemoryQuestionPlace.room)
        #expect(shown.maxY >= menu.frame.midY + CentralMemoryQuestionPlace.room)
        if row == 900 { #expect(shown.minY == 500, "a list with room does not move") }
    }

    /// The room is enough for the question at the largest text size.
    @Test func theQuestionIsNotTallerThanItsRoom() throws {
        var fonts = AppFonts()
        fonts.textSize = 24
        let long = Array(repeating: "Staging deploys on Friday.", count: 12).joined(separator: " ")
        let question = CentralMemoryDeleteQuestion(text: long, line: "Agents stop reading it on their next turn. This cannot be undone.") { _ in }
        let renderer = ImageRenderer(content: question.frame(width: 300).environment(\.appFonts, fonts))
        let image = try #require(ConversationMemorySettingsView.$drawnForTest.withValue(true) { renderer.cgImage })
        #expect(CGFloat(image.height) <= 2 * CentralMemoryQuestionPlace.room)
    }
}
#endif
