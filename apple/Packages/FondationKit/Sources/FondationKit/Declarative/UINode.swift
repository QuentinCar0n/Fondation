import Foundation

// Declarative UI of tier B extensions: mirror of `crates/fondation-protocol/src/ext_ui.rs`.
// Additive: an unknown node type, or a node this app cannot read, decodes as `.unknown` and
// renders as a small placeholder; the rest of the tree stays.

public struct UINodeAction: Decodable, Equatable, Sendable {
    public let id: String
    public init(id: String) { self.id = id }
}

public enum UINodeAxis: String, Decodable, Equatable, Sendable {
    case vertical, horizontal, unknown
    public init(from decoder: Decoder) throws {
        self = UINodeAxis(rawValue: (try? decoder.singleValueContainer().decode(String.self)) ?? "") ?? .unknown
    }
}

public enum UINodeFieldKind: String, Decodable, Equatable, Sendable {
    case text, toggle, number, unknown
    public init(from decoder: Decoder) throws {
        self = UINodeFieldKind(rawValue: (try? decoder.singleValueContainer().decode(String.self)) ?? "") ?? .unknown
    }
}

public struct UINodeField: Decodable, Equatable, Sendable, Identifiable {
    public let id: String
    public let label: String
    public let kind: UINodeFieldKind
    public let value: String?
    public let placeholder: String?

    public init(id: String, label: String, kind: UINodeFieldKind = .text, value: String? = nil, placeholder: String? = nil) {
        self.id = id
        self.label = label
        self.kind = kind
        self.value = value
        self.placeholder = placeholder
    }

    enum CodingKeys: String, CodingKey { case id, label, kind, value, placeholder }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = (try? c.decodeIfPresent(String.self, forKey: .label)) ?? id
        kind = (try? c.decodeIfPresent(UINodeFieldKind.self, forKey: .kind)) ?? .text
        value = try? c.decodeIfPresent(String.self, forKey: .value)
        placeholder = try? c.decodeIfPresent(String.self, forKey: .placeholder)
    }
}

public struct UINodePoint: Decodable, Equatable, Sendable {
    /// Unix milliseconds.
    public let t: Int64
    public let v: Double
}

public struct UINodeSeries: Decodable, Equatable, Sendable {
    public let name: String
    public let points: [UINodePoint]

    enum CodingKeys: String, CodingKey { case name, points }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        points = (try? c.decodeIfPresent([UINodePoint].self, forKey: .points)) ?? []
    }
}

/// Colour role of a bar, a gauge or a row; the app picks the colour. Unknown roles read as primary.
public enum UINodeTone: String, Decodable, Equatable, Sendable {
    case primary, secondary, warning, critical
    public init(from decoder: Decoder) throws {
        self = UINodeTone(rawValue: (try? decoder.singleValueContainer().decode(String.self)) ?? "") ?? .primary
    }
}

public struct UINodeGauge: Decodable, Equatable, Sendable {
    public var value: Double
    public var min: Double = 0
    public var max: Double = 1
    public var label = ""
    /// "ring", else the linear gauge.
    public var style: String?
    /// The value ready to show ("42%").
    public var valueLabel: String?
    public var tone: UINodeTone = .primary

    enum CodingKeys: String, CodingKey { case value, min, max, label, style, tone, valueLabel = "value_label" }

    public init(value: Double, min: Double = 0, max: Double = 1, label: String = "", style: String? = nil,
                valueLabel: String? = nil, tone: UINodeTone = .primary) {
        self.value = value
        self.min = min
        self.max = max
        self.label = label
        self.style = style
        self.valueLabel = valueLabel
        self.tone = tone
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        value = try c.decode(Double.self, forKey: .value)
        min = (try? c.decodeIfPresent(Double.self, forKey: .min)) ?? 0
        max = (try? c.decodeIfPresent(Double.self, forKey: .max)) ?? 1
        label = (try? c.decodeIfPresent(String.self, forKey: .label)) ?? ""
        style = try? c.decodeIfPresent(String.self, forKey: .style)
        valueLabel = try? c.decodeIfPresent(String.self, forKey: .valueLabel)
        tone = (try? c.decodeIfPresent(UINodeTone.self, forKey: .tone)) ?? .primary
    }
}

/// One tab; the app keeps the chosen `id` between two renders.
public struct UINodeTab: Decodable, Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let child: UINode

    public init(id: String, title: String, child: UINode) {
        self.id = id
        self.title = title
        self.child = child
    }

    enum CodingKeys: String, CodingKey { case id, title, child }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? id
        child = (try? c.decodeIfPresent(UINode.self, forKey: .child)) ?? .unknown
    }
}

/// One layer of stacked bars, from the bottom up.
public struct UINodeBarSeries: Decodable, Equatable, Sendable {
    public let name: String
    public let tone: UINodeTone

    public init(name: String, tone: UINodeTone = .primary) {
        self.name = name
        self.tone = tone
    }

    enum CodingKeys: String, CodingKey { case name, tone }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        tone = (try? c.decodeIfPresent(UINodeTone.self, forKey: .tone)) ?? .primary
    }
}

/// Bars side by side, oldest first; each bar has one value per series.
public struct UINodeBars: Decodable, Equatable, Sendable {
    public var series: [UINodeBarSeries]
    public var bars: [[Double]]
    /// Top of the scale; nil: the highest bar.
    public var max: Double?
    public var maxLabel: String?
    /// What the bars cover ("Last 60 s").
    public var period: String?
    /// What VoiceOver reads instead of the bars.
    public var summary: String?

    public init(series: [UINodeBarSeries], bars: [[Double]], max: Double? = nil, maxLabel: String? = nil,
                period: String? = nil, summary: String? = nil) {
        self.series = series
        self.bars = bars
        self.max = max
        self.maxLabel = maxLabel
        self.period = period
        self.summary = summary
    }

    enum CodingKeys: String, CodingKey { case series, bars, max, period, summary, maxLabel = "max_label" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        series = (try? c.decodeIfPresent([UINodeBarSeries].self, forKey: .series)) ?? []
        bars = (try? c.decodeIfPresent([[Double]].self, forKey: .bars)) ?? []
        max = try? c.decodeIfPresent(Double.self, forKey: .max)
        maxLabel = try? c.decodeIfPresent(String.self, forKey: .maxLabel)
        period = try? c.decodeIfPresent(String.self, forKey: .period)
        summary = try? c.decodeIfPresent(String.self, forKey: .summary)
    }
}

/// One row: a label, a value ready to show, and a bar when `fraction` (0 to 1) is set.
public struct UINodeMeterRow: Decodable, Equatable, Sendable {
    public let label: String
    public let value: String
    public let fraction: Double?
    public let tone: UINodeTone

    public init(label: String, value: String, fraction: Double? = nil, tone: UINodeTone = .primary) {
        self.label = label
        self.value = value
        self.fraction = fraction
        self.tone = tone
    }

    enum CodingKeys: String, CodingKey { case label, value, fraction, tone }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = (try? c.decodeIfPresent(String.self, forKey: .label)) ?? ""
        value = (try? c.decodeIfPresent(String.self, forKey: .value)) ?? ""
        fraction = try? c.decodeIfPresent(Double.self, forKey: .fraction)
        tone = (try? c.decodeIfPresent(UINodeTone.self, forKey: .tone)) ?? .primary
    }
}

public indirect enum UINode: Decodable, Equatable, Sendable {
    case text(String, style: String?)
    case list([UINode])
    case form(id: String, fields: [UINodeField], submit: UINodeAction)
    case button(title: String, action: UINodeAction, role: String?)
    case timeChart(series: [UINodeSeries], unit: String?)
    case gauge(UINodeGauge)
    case tabs([UINodeTab])
    case section(title: String, trailing: String?, child: UINode)
    case stackedBars(UINodeBars)
    case meterList([UINodeMeterRow])
    case table(columns: [String], rows: [[String]])
    case image(assetURL: String, alt: String)
    case videoStream(streamURL: String, codecHint: String?)
    case approvalCard(requestId: String)
    case stack(axis: UINodeAxis, children: [UINode])
    case unknown

    enum K: String, CodingKey {
        case type, text, style, items, id, fields, submit, title, action, role, series, unit, trailing, child
        case columns, rows, alt, axis, children
        case assetURL = "asset_url", streamURL = "stream_url", codecHint = "codec_hint", requestId = "request_id"
    }

    /// A list of nodes where each unreadable node becomes `.unknown` instead of failing the list.
    struct Lenient: Decodable {
        let nodes: [UINode]
        init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            var out: [UINode] = []
            while !c.isAtEnd {
                out.append((try? c.decode(UINode.self)) ?? { _ = try? c.decode(Skip.self); return .unknown }())
            }
            nodes = out
        }
    }

    /// Accepts any JSON value: moves the list past a value that is not a node.
    private struct Skip: Decodable { init(from decoder: Decoder) throws {} }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        func s(_ k: K) -> String? { try? c.decodeIfPresent(String.self, forKey: k) }
        func nodes(_ k: K) -> [UINode] { (try? c.decodeIfPresent(Lenient.self, forKey: k))?.nodes ?? [] }
        switch s(.type) ?? "" {
        case "text":
            guard let text = s(.text) else { self = .unknown; return }
            self = .text(text, style: s(.style))
        case "list":
            self = .list(nodes(.items))
        case "form":
            guard let id = s(.id), let submit = try? c.decode(UINodeAction.self, forKey: .submit) else { self = .unknown; return }
            self = .form(id: id, fields: (try? c.decodeIfPresent([UINodeField].self, forKey: .fields)) ?? [], submit: submit)
        case "button":
            guard let title = s(.title), let action = try? c.decode(UINodeAction.self, forKey: .action) else { self = .unknown; return }
            self = .button(title: title, action: action, role: s(.role))
        case "time_chart":
            self = .timeChart(series: (try? c.decodeIfPresent([UINodeSeries].self, forKey: .series)) ?? [], unit: s(.unit))
        case "gauge":
            guard let gauge = try? UINodeGauge(from: decoder) else { self = .unknown; return }
            self = .gauge(gauge)
        case "tabs":
            self = .tabs((try? c.decodeIfPresent([UINodeTab].self, forKey: .items)) ?? [])
        case "section":
            guard let title = s(.title) else { self = .unknown; return }
            self = .section(title: title, trailing: s(.trailing), child: (try? c.decodeIfPresent(UINode.self, forKey: .child)) ?? .unknown)
        case "stacked_bars":
            guard let bars = try? UINodeBars(from: decoder) else { self = .unknown; return }
            self = .stackedBars(bars)
        case "meter_list":
            self = .meterList((try? c.decodeIfPresent([UINodeMeterRow].self, forKey: .rows)) ?? [])
        case "table":
            self = .table(columns: (try? c.decodeIfPresent([String].self, forKey: .columns)) ?? [],
                          rows: (try? c.decodeIfPresent([[String]].self, forKey: .rows)) ?? [])
        case "image":
            guard let url = s(.assetURL) else { self = .unknown; return }
            self = .image(assetURL: url, alt: s(.alt) ?? "")
        case "video_stream":
            guard let url = s(.streamURL) else { self = .unknown; return }
            self = .videoStream(streamURL: url, codecHint: s(.codecHint))
        case "approval_card":
            guard let id = s(.requestId) else { self = .unknown; return }
            self = .approvalCard(requestId: id)
        case "stack":
            self = .stack(axis: (try? c.decodeIfPresent(UINodeAxis.self, forKey: .axis)) ?? .vertical, children: nodes(.children))
        default:
            self = .unknown
        }
    }

    /// Decodes a node, or `.unknown` when the data is not a node at all.
    public static func decode(_ data: Data) -> UINode {
        (try? JSONDecoder().decode(UINode.self, from: data)) ?? .unknown
    }

    /// Decodes a list of nodes, keeping the readable ones in place.
    public static func decodeList(_ data: Data) -> [UINode] {
        (try? JSONDecoder().decode(Lenient.self, from: data))?.nodes ?? []
    }
}
