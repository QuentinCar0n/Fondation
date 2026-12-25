import Testing
@testable import VitalsCore

@Test func clockIsMonotonic() {
    let a = Clock.nowNanos()
    let b = Clock.nowNanos()
    #expect(a > 0); #expect(b >= a)
}
