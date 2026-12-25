@testable import FondationKit
import Testing
import WebKit

@MainActor
struct InlineHTMLViewTests {
    @Test func aPageInAChatHasAStoreInMemory() {
        #expect(!InlineHTMLView.configuration().websiteDataStore.isPersistent)
    }
}
