import Testing
@testable import VitalsCore

@Test func historyDropsOldest() {
    var h = History<Int>(capacity: 3)
    for i in 1...5 { h.append(i) }
    #expect(h.values == [3, 4, 5]); #expect(h.count == 3); #expect(h.last == 5)
    #expect(h.suffix(2) == [4, 5]); #expect(h.suffix(10) == [3, 4, 5])
}

/// suffix reads the ring buffer in place; it must match `values.suffix` before and after wrapping.
@Test func historySuffixMatchesValuesAcrossWrap() {
    var h = History<Int>(capacity: 5)
    for i in 1...12 {
        h.append(i)
        for n in 0...7 { #expect(h.suffix(n) == Array(h.values.suffix(n)), "after \(i), n \(n)") }
    }
    #expect(History<Int>(capacity: 5).suffix(3) == [])
    #expect(h.suffix(-1) == [])
}
