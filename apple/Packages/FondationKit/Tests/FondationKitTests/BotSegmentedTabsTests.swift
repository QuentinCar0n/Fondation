import SwiftUI
import Testing
@testable import FondationKit

@Suite("Bot segmented tabs")
struct BotSegmentedTabsTests {
    @Test func segmentsAreEnabledUnlessSaidOtherwise() {
        #expect(BotSegment(id: 1, title: "Session").enabled)
        #expect(!BotSegment(id: 2, title: "Virtual machine", enabled: false).enabled)
    }

    @Test func disabledSegmentReadsDimmerThanAnUnchosenOne() {
        for scheme in [ColorScheme.light, .dark] {
            let off = BotSegmentLook.text(on: false, enabled: false, scheme)
            #expect(off == DataSurface.tertiary(scheme))
            #expect(off != BotSegmentLook.text(on: false, enabled: true, scheme))
            #expect(BotSegmentLook.text(on: true, enabled: true, scheme) == DataSurface.primary(scheme))
            // A disabled segment stays dimmed even when it is the chosen one.
            #expect(BotSegmentLook.text(on: true, enabled: false, scheme) == off)
        }
    }
}
