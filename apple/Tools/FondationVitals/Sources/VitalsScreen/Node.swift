import Foundation

/// JSON as the extension writes it. Numbers are rounded to 3 decimals and a non-finite number is
/// `null`, so an answer is always valid JSON.
public enum JSON: Encodable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool), array([JSON]), object([String: JSON]), null

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case let .string(v): try c.encode(v)
        case let .number(v): if v.isFinite { try c.encode((v * 1000).rounded() / 1000) } else { try c.encodeNil() }
        case let .bool(v): try c.encode(v)
        case let .array(v): try c.encode(v)
        case let .object(v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }

    /// One line, without a line break.
    public var line: String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    public subscript(_ key: String) -> JSON? { if case let .object(o) = self { o[key] } else { nil } }
    public var text: String? { if case let .string(s) = self { s } else { nil } }
    public var items: [JSON] { if case let .array(a) = self { a } else { [] } }
}

/// The declarative nodes the screen uses (`crates/fondation-protocol/src/ext_ui.rs`).
enum Node {
    enum Tone: String { case primary, secondary, warning, critical }

    private static func node(_ type: String, _ fields: [String: JSON?]) -> JSON {
        var o = fields.compactMapValues { $0 }
        o["type"] = .string(type)
        return .object(o)
    }

    private static func string(_ s: String?) -> JSON? { s.map(JSON.string) }

    static func text(_ s: String, style: String) -> JSON { node("text", ["text": .string(s), "style": .string(style)]) }

    static func stack(_ children: [JSON], horizontal: Bool = false) -> JSON {
        node("stack", ["axis": .string(horizontal ? "horizontal" : "vertical"), "children": .array(children)])
    }

    static func tabs(_ items: [(id: String, title: String, child: JSON)]) -> JSON {
        node("tabs", ["items": .array(items.map { .object(["id": .string($0.id), "title": .string($0.title), "child": $0.child]) })])
    }

    static func section(_ title: String, _ trailing: String? = nil, _ child: JSON) -> JSON {
        node("section", ["title": .string(title), "trailing": string(trailing), "child": child])
    }

    static func ring(_ fraction: Double, label: String, value: String, tone: Tone = .primary) -> JSON {
        node("gauge", ["style": .string("ring"), "value": .number(fraction), "label": .string(label),
                       "value_label": .string(value), "tone": .string(tone.rawValue)])
    }

    static func bars(_ series: [(String, Tone)], _ bars: [[Double]], max: Double, maxLabel: String? = nil,
                     period: String? = nil, summary: String) -> JSON {
        node("stacked_bars", [
            "series": .array(series.map { .object(["name": .string($0.0), "tone": .string($0.1.rawValue)]) }),
            "bars": .array(bars.map { .array($0.map(JSON.number)) }),
            "max": .number(max), "max_label": string(maxLabel), "period": string(period), "summary": .string(summary),
        ])
    }

    static func meters(_ rows: [Row]) -> JSON {
        node("meter_list", ["rows": .array(rows.map { r in
            var o: [String: JSON] = ["label": .string(r.label), "value": .string(r.value)]
            if let f = r.fraction { o["fraction"] = .number(f) }
            if r.tone != .primary { o["tone"] = .string(r.tone.rawValue) }
            return .object(o)
        })])
    }

    struct Row {
        var label: String
        var value: String
        var fraction: Double?
        var tone = Tone.primary
        init(_ label: String, _ value: String, _ fraction: Double? = nil, tone: Tone = .primary) {
            self.label = label
            self.value = value
            self.fraction = fraction
            self.tone = tone
        }
    }
}
