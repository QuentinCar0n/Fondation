import Testing
@testable import FondationKit

@Suite struct ThreadRowLayoutTests {
    @Test func emptyOrBrokenStoredValuesGiveTheStandardRow() {
        #expect(ThreadRowLayout.decode("") == .standard)
        #expect(ThreadRowLayout.decode("{") == .standard)
    }

    @Test func storedLayoutsGainMissingItemsAndLoseUnknownOnes() {
        let raw = #"{"top":["title","bogus"],"middle":["branch","branch"],"bottom":["pullRequest"],"hidden":["spacer-3"]}"#
        let l = ThreadRowLayout.decode(raw)
        // Missing items go back, in order, where the standard row has them.
        #expect(l.top == ["title", "projectIcon", "time"])
        #expect(l.middle == ["branch"])
        #expect(l.bottom == ["pullRequest", "environment", "issues", "provider"])
        #expect(l.lane(of: "subagents") == "hidden")
        #expect(l.hidden.allSatisfy { !ThreadRowLayout.isSpacer($0) })
        #expect(ThreadRowLayout.decode(l.encoded) == l)
    }

    @Test func theTitleStaysOnTopAndSpacersDroppedOnHiddenGoAway() {
        var l = ThreadRowLayout.standard
        l.move("title", to: "hidden")
        l.move("title", to: "bottom")
        #expect(l.lane(of: "title") == "top")
        let raw = #"{"top":["time"],"middle":["title"],"bottom":[],"hidden":[]}"#
        #expect(ThreadRowLayout.decode(raw).top == ["time", "title", "projectIcon"])
        l.move("spacer-1", to: "hidden")
        #expect(l.lane(of: "spacer-1") == nil)
        l.addSpacer()
        #expect(l.bottom.last == "spacer-1")
        l.addSpacer()
        #expect(l.bottom.last == "spacer-2")
    }

    @Test func moveShiftAndSwitches() {
        var l = ThreadRowLayout.standard
        l.move("branch", to: "middle")
        #expect(l.middle == ["branch"] && l.shows("branch"))
        l.move("subagents", to: "middle", at: 0)
        #expect(l.middle == ["subagents", "branch"])
        l.shift("subagents", by: 1)
        #expect(l.middle == ["branch", "subagents"])
        l.shift("subagents", by: 1) // already last
        #expect(l.middle == ["branch", "subagents"])
        l.setShown("provider", false)
        #expect(!l.shows("provider") && l.hidden.contains("provider"))
        l.setShown("provider", true)
        #expect(l.lane(of: "provider") == "bottom")
    }

    @Test func linesDropEmptyLinesUnlessRowsKeepTheSameHeight() {
        var l = ThreadRowLayout.standard
        l.move("branch", to: "middle")
        // A thread with no branch, no pull request, no issue, one environment: only the provider shows.
        let present: (String) -> Bool = { ["projectIcon", "title", "time", "provider"].contains($0) }
        let fit = l.lines(present: present, sameHeight: false)
        #expect(fit.top == ["projectIcon", "title", "time"])
        #expect(fit.below == [["spacer-1", "provider"]])
        let same = l.lines(present: present, sameHeight: true)
        #expect(same.below == [[], ["spacer-1", "provider"]])
    }

    @Test func anErrorKeepsTheLineUnderTheTop() {
        var l = ThreadRowLayout.standard
        for id in ["environment", "issues", "pullRequest", "provider"] { l.setShown(id, false) }
        let present: (String) -> Bool = { _ in true }
        #expect(l.lines(present: present, sameHeight: false).below.isEmpty)
        #expect(l.lines(present: present, sameHeight: false, needsLine: true).below == [["spacer-1"]])
        // Nothing left to draw below: even Same height adds no line.
        #expect(l.lines(present: present, sameHeight: true).below.isEmpty)
    }
}
