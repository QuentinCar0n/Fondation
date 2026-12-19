import Foundation
import Testing
@testable import FondationWidgetCore

@Suite struct CustomWidgetModelTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func decode(_ json: String) throws -> CustomWidget {
        try JSONDecoder().decode(CustomWidget.self, from: Data(json.utf8))
    }

    var widget: CustomWidget {
        get throws {
            try decode("""
            {"id":"wgt_1","name":"Inbox","state":{"done":false,"n":2},"liveState":{"n":5},
             "actions":{"done":{"kind":"toggle","key":"done"},"more":{"kind":"increment","key":"n","by":2},
                        "next":{"kind":"page","list":"inbox"},"prev":{"kind":"page","list":"inbox","by":-1},
                        "reset":{"kind":"reset"},"refresh":{"kind":"refresh"}},
             "layouts":{"medium":{"type":"text","text":"hi"}},
             "resolved":{"data":{"inbox":[{"title":"A"},{"title":"B"},{"title":"C"}],"tide":["1.5",2,3.25],
                         "trip":{"date":"2027-01-11T09:00:00Z","city":"Lisbon"}},"errors":{},"updatedAtMs":1}}
            """)
        }
    }

    @Test func decodesWithDefaults() throws {
        let w = try decode(#"{"name":"X","layouts":{}}"#)
        #expect(w.refreshMinutes == 30)
        #expect(w.resolved.data.isEmpty)
        #expect(w.id == "")
    }

    @Test func layoutFallsBackToClosestFamily() throws {
        let w = try widget
        #expect(w.layout(for: "small") != nil)
        #expect(w.layout(for: "large") != nil)
        let empty = try decode(#"{"name":"X","layouts":{}}"#)
        #expect(empty.layout(for: "small") == nil)
    }

    @Test func bindingsKeepTypesAndInterpolate() throws {
        let c = CustomWidgetContext(widget: try widget, now: now)
        #expect(c.resolve(.string("{{data.inbox | count}}")) == .number(3))
        #expect(c.resolve(.string("{{data.inbox | count}} unread")) == .string("3 unread"))
        #expect(c.resolve(.string("{{data.inbox.1.title}}")) == .string("B"))
        #expect(c.resolve(.string("{{data.tide | max}} ft")) == .string("3.25 ft"))
        #expect(c.resolve(.string("{{data.tide | min}}")) == .number(1.5))
        #expect(c.resolve(.string("{{state.n}}")) == .number(5))
        #expect(c.resolve(.string("{{state.done | not}}")) == .bool(true))
        #expect(c.resolve(.string("{{data.missing.deep}}")) == .null)
        #expect(c.resolve(.string("plain")) == .string("plain"))
        #expect(c.with(item: .object(["title": .string("Z")])).text(.string("Re: {{item.title}}")) == "Re: Z")
        #expect(c.resolve(.string("{{data.tide | sum | fixed1}}")) == .string("6.8"))
        #expect(c.resolve(.number(0.42)) == .number(0.42))
        #expect(CustomWidgetContext.filter("percent", .number(0.42), now: now) == .string("42%"))
    }

    @Test func daysUntilADate() throws {
        let c = CustomWidgetContext(widget: try widget, now: Date(timeIntervalSince1970: 1_799_971_200 + 3600)) // 2027-01-15 01:00 UTC
        let days = c.resolve(.string("{{data.trip.date | days}}"))
        // 2027-01-11 is in the past here: never negative.
        #expect(days == .number(0))
        let earlier = CustomWidgetContext(widget: try widget, now: Date(timeIntervalSince1970: 1_799_366_400)) // 2027-01-08
        #expect((earlier.resolve(.string("{{data.trip.date | days}}")).double ?? 0) >= 2)
    }

    @Test func localActionsMatchTheDaemon() throws {
        var w = try widget
        let ok_done = w.applyLocally(action: "done"); #expect(ok_done)
        #expect(w.effectiveState["done"] == .bool(true))
        let ok_more = w.applyLocally(action: "more"); #expect(ok_more)
        #expect(w.effectiveState["n"] == .number(7))
        w.applyLocally(action: "prev")
        #expect(w.effectiveState["page.inbox"] == .number(0))
        w.applyLocally(action: "next")
        #expect(w.effectiveState["page.inbox"] == .number(1))
        let no_refresh = w.applyLocally(action: "refresh"); #expect(!no_refresh)
        let no_missing = w.applyLocally(action: "missing"); #expect(!no_missing)
        w.applyLocally(action: "reset")
        #expect(w.liveState.isEmpty)
        #expect(w.effectiveState == w.state)
    }

    @Test func weatherAndDegreeFilters() {
        #expect(CustomWidgetContext.filter("deg", .number(62.6), now: now) == .string("63°"))
        #expect(CustomWidgetContext.filter("weatherSymbol", .number(0), now: now) == .string("sun.max.fill"))
        #expect(CustomWidgetContext.filter("weatherText", .number(63), now: now) == .string("Rain"))
    }

    @Test func incrementStaysWithinBounds() throws {
        var w = try decode("""
        {"name":"Water","state":{"glasses":1},"layouts":{},
         "actions":{"less":{"kind":"increment","key":"glasses","by":-1,"min":0},
                    "more":{"kind":"increment","key":"glasses","by":5,"max":8}}}
        """)
        w.applyLocally(action: "less"); w.applyLocally(action: "less")
        #expect(w.effectiveState["glasses"] == .number(0))
        w.applyLocally(action: "more"); w.applyLocally(action: "more")
        #expect(w.effectiveState["glasses"] == .number(8))
    }

    @Test func textOfNumbers() {
        #expect(JSONValue.number(3).text == "3")
        #expect(JSONValue.number(2.5).text == "2.5")
        #expect(JSONValue.number(1.0 / 3.0).text == "0.33")
        #expect(JSONValue.array([.number(1), .string("a")]).text == "1, a")
    }

    @Test func roundTripsThroughJSON() throws {
        let w = try widget
        let again = try JSONDecoder().decode(CustomWidget.self, from: try JSONEncoder().encode(w))
        #expect(again == w)
    }
}
