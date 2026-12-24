import SwiftUI
import Testing
@testable import FondationWidgetCore

/// The mark the dictation Live Activity shows (#19).
@Suite struct FondationMarkTests {
    @Test func bothBladesFillTheirHeightAndMeetAtTheSpine() {
        let rect = CGRect(x: 0, y: 0, width: 30 * FondationMark.ratio, height: 30)
        let left = FondationMarkShape(.left).path(in: rect).boundingRect
        let right = FondationMarkShape(.right).path(in: rect).boundingRect
        #expect(abs(left.height - 30) < 0.01 && abs(right.height - 30) < 0.01)
        #expect(left.minX >= -0.01 && right.maxX <= rect.maxX + 0.01)
        #expect(left.maxX < rect.midX && right.minX > rect.midX)
    }

    /// Dynamic Island, compact: the system gives the leading side about 36 pt of height.
    @Test func theMarkIsTallerThanWide() {
        #expect(FondationMark.ratio > 0.3 && FondationMark.ratio < 0.4)
    }
}
