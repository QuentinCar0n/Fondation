import Testing
@testable import FondationMobile

/// A sub-agent opens over its chat, so Back returns to it (#12).
@MainActor struct RelatedChatRouteTests {
    @Test func aSubagentOpensOverItsChat() {
        #expect(MobileLaunchRoute.related("a", over: true, in: [.chatsList, .thread("main")]) == [.chatsList, .thread("main"), .thread("a")])
    }

    @Test func openParentReturnsToTheChatUnderIt() {
        #expect(MobileLaunchRoute.related("main", over: false, in: [.thread("main"), .thread("a")]) == [.thread("main")])
    }

    @Test func aChatThatIsNotRelatedTakesThePlaceOfTheTopOne() {
        #expect(MobileLaunchRoute.related("other", over: false, in: [.thread("main")]) == nil)
    }
}
