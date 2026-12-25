import Foundation
import Testing
@testable import FondationKit

/// The sidebar of the Mac marks the place that is open, and a press on a chat always shows it.
@MainActor
struct SidebarPlaceTests {
    @Test func aPageTakesTheMarkFromTheChat() {
        for page in MainPageDescriptor.macCore where page != .macUsage {
            #expect(SidebarPlace.markedChat("A", page: page.id) == nil, "\(page.title) and the chat are both marked")
        }
    }

    @Test func theChatIsMarkedWhileItShows() {
        #expect(SidebarPlace.markedChat("A", page: nil) == "A")
        #expect(SidebarPlace.markedChat("A", page: MainPageDescriptor.macUsage.id) == "A")
        #expect(SidebarPlace.markedChat(nil, page: nil) == nil)
    }

    @Test func theOpenChatAskedAgainTellsTheWindow() {
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
        let told = Told()
        let token = NotificationCenter.default.addObserver(forName: .fondationOpenChatAskedAgain, object: store, queue: nil) { _ in told.count += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        store.selectedThreadId = "A"
        store.openChat("B")
        #expect(told.count == 0, "a new chat changes the selection, which the window sees by itself")
        store.selectedThreadId = "A"
        store.openChat("A")
        #expect(told.count == 1, "the chat stays under the open page")
    }
}

private final class Told: @unchecked Sendable { var count = 0 }
