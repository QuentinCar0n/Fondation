import Testing
@testable import FondationWidgetCore

struct ApprovalNotificationCategoryTests {
    /// What a computer can push, with this version of Fondation or an older one.
    @Test func aPushOffersOpenAndNotAllow() throws {
        for pushed in ["fondation.approval", "fondation.approval.bot", "fondation.approval.open"] {
            let category = try #require(ApprovalNotificationCategory(rawValue: pushed))
            #expect(category.buttons == [.open, .notNow], "\(pushed)")
        }
    }

    @Test func onlyAWholeRequestWrittenHereOffersAllow() {
        for isBot in [false, true] {
            #expect(ApprovalNotificationCategory.local(isBot: isBot, isWhole: true).buttons == [.allow, .notNow])
            #expect(ApprovalNotificationCategory.local(isBot: isBot, isWhole: false).buttons == [.open, .notNow])
        }
    }
}
