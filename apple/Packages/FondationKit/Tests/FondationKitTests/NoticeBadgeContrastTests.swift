import Testing
@testable import FondationKit

@Suite("Notice bell badge")
struct NoticeBadgeContrastTests {
    /// The white count on the bell badge reads at 7:1 for its 10 pt text. The system red (#FF3B30)
    /// read at 3.5:1, and the iOS accessibility audit (E2E G3) flagged the "1" even at 5.4:1.
    @MainActor @Test func badgeCountReadsOnItsFill() {
        #expect(DataContrast.ratio(0xFFFFFF, NoticeInboxButton.badgeFillHex) >= 7)
        #expect(DataContrast.ratio(0xFFFFFF, 0xFF3B30) < 4.5)
    }
}
