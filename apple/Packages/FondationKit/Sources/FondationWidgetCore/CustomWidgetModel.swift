import FondationHTTP
import Foundation

// Custom widgets ("Make your own widgets"): the model of a widget written in Fondation widget spec v1
// (crates/fondation-remote/src/widgets/spec.md), its bindings, its local actions, its App Group cache and
// the daemon client. Shared by the app (gallery, management, previews) and the widget extension (render,
// buttons). No SwiftUI here: the renderer lives in FondationMobile/Shared/CustomWidgetRenderer.swift.

/// Any JSON value.
public enum JSONValue: Codable, Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    public var object: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }

    public var double: Double? {
        switch self {
        case .number(let n): return n
        case .string(let s): return Double(s.trimmingCharacters(in: .whitespaces))
        case .bool(let b): return b ? 1 : 0
        default: return nil
        }
    }

    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }

    public var isTruthy: Bool {
        switch self {
        case .null: return false
        case .bool(let b): return b
        case .number(let n): return n != 0
        case .string(let s): return !s.isEmpty && s != "false" && s != "0"
        case .array(let a): return !a.isEmpty
        case .object(let o): return !o.isEmpty
        }
    }

    /// How a value reads inside text: integers with no ".0", short decimals.
    public var text: String {
        switch self {
        case .null: return ""
        case .bool(let b): return b ? "true" : "false"
        case .number(let n):
            if n.rounded() == n, abs(n) < 1e15 { return String(Int64(n)) }
            return String(format: "%.2f", n).replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
        case .string(let s): return s
        case .array(let a): return a.map(\.text).joined(separator: ", ")
        case .object: return ""
        }
    }
}

public struct CustomWidgetResolved: Codable, Equatable, Sendable {
    public var data: [String: JSONValue]
    public var errors: [String: JSONValue]
    public var updatedAtMs: Int64

    public init(data: [String: JSONValue] = [:], errors: [String: JSONValue] = [:], updatedAtMs: Int64 = 0) {
        self.data = data
        self.errors = errors
        self.updatedAtMs = updatedAtMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        data = try c.decodeIfPresent([String: JSONValue].self, forKey: .data) ?? [:]
        errors = try c.decodeIfPresent([String: JSONValue].self, forKey: .errors) ?? [:]
        updatedAtMs = try c.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
    }
}

/// One saved widget (daemon `Widget`).
public struct CustomWidget: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var description: String
    public var template: String?
    public var threadId: String?
    public var refreshMinutes: Int
    public var style: [String: JSONValue]
    public var state: [String: JSONValue]
    public var liveState: [String: JSONValue]
    public var sources: [String: JSONValue]
    public var actions: [String: JSONValue]
    public var layouts: [String: JSONValue]
    public var createdAtMs: Int64
    public var updatedAtMs: Int64
    public var resolved: CustomWidgetResolved

    public init(id: String, name: String, description: String = "", template: String? = nil, threadId: String? = nil,
                refreshMinutes: Int = 30, style: [String: JSONValue] = [:], state: [String: JSONValue] = [:],
                liveState: [String: JSONValue] = [:], sources: [String: JSONValue] = [:], actions: [String: JSONValue] = [:],
                layouts: [String: JSONValue] = [:], createdAtMs: Int64 = 0, updatedAtMs: Int64 = 0,
                resolved: CustomWidgetResolved = .init()) {
        self.id = id
        self.name = name
        self.description = description
        self.template = template
        self.threadId = threadId
        self.refreshMinutes = refreshMinutes
        self.style = style
        self.state = state
        self.liveState = liveState
        self.sources = sources
        self.actions = actions
        self.layouts = layouts
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.resolved = resolved
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Widget"
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        template = try c.decodeIfPresent(String.self, forKey: .template)
        threadId = try c.decodeIfPresent(String.self, forKey: .threadId)
        refreshMinutes = try c.decodeIfPresent(Int.self, forKey: .refreshMinutes) ?? 30
        style = try c.decodeIfPresent([String: JSONValue].self, forKey: .style) ?? [:]
        state = try c.decodeIfPresent([String: JSONValue].self, forKey: .state) ?? [:]
        liveState = try c.decodeIfPresent([String: JSONValue].self, forKey: .liveState) ?? [:]
        sources = try c.decodeIfPresent([String: JSONValue].self, forKey: .sources) ?? [:]
        actions = try c.decodeIfPresent([String: JSONValue].self, forKey: .actions) ?? [:]
        layouts = try c.decodeIfPresent([String: JSONValue].self, forKey: .layouts) ?? [:]
        createdAtMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? 0
        updatedAtMs = try c.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        resolved = try c.decodeIfPresent(CustomWidgetResolved.self, forKey: .resolved) ?? .init()
    }

    /// `state` with the taps' changes over it.
    public var effectiveState: [String: JSONValue] { state.merging(liveState) { _, live in live } }

    /// The root node for a family, else the closest family that has one.
    public func layout(for family: String) -> JSONValue? {
        let order: [String] = switch family {
        case "small": ["small", "medium", "large"]
        case "large": ["large", "medium", "small"]
        default: ["medium", "large", "small"]
        }
        return order.lazy.compactMap { layouts[$0] }.first
    }

    /// Names of the source errors, for the management screen.
    public var errorSummary: String? {
        guard !resolved.errors.isEmpty else { return nil }
        return resolved.errors.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.text)" }.joined(separator: "\n")
    }

    /// Applies an action's state change on the phone at once, as the daemon does (`resolve::apply_action`).
    /// Returns false when the action only acts on the Mac (refresh, command) or opens a URL.
    @discardableResult
    public mutating func applyLocally(action name: String) -> Bool {
        guard let action = actions[name], let kind = action["kind"]?.string else { return false }
        var s = effectiveState
        let key = action["key"]?.string
        switch kind {
        case "set":
            guard let key else { return false }
            s[key] = action["value"] ?? .null
        case "toggle":
            guard let key else { return false }
            s[key] = .bool(!(s[key]?.isTruthy ?? false))
        case "increment":
            guard let key else { return false }
            var next = (s[key]?.double ?? 0) + (action["by"]?.double ?? 1)
            if let lo = action["min"]?.double { next = max(next, lo) }
            if let hi = action["max"]?.double { next = min(next, hi) }
            s[key] = .number(next)
        case "page":
            guard let list = action["list"]?.string else { return false }
            let k = "page.\(list)"
            s[k] = .number(max(0, (s[k]?.double ?? 0) + (action["by"]?.double ?? 1)))
        case "reset":
            s = state
        default:
            return false
        }
        liveState = s.filter { state[$0.key] != $0.value }
        return true
    }
}

/// A gallery entry (`GET /api/widgets/templates`).
public struct CustomWidgetTemplate: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var description: String
    public var prompt: String
    public var widget: CustomWidget
}

// MARK: - Bindings

/// `{{path | filter}}` bindings (spec "Bindings").
public struct CustomWidgetContext: Sendable {
    public var data: [String: JSONValue]
    public var state: [String: JSONValue]
    public var item: JSONValue?
    public var now: Date

    public init(data: [String: JSONValue], state: [String: JSONValue], item: JSONValue? = nil, now: Date) {
        self.data = data
        self.state = state
        self.item = item
        self.now = now
    }

    public init(widget: CustomWidget, now: Date) {
        self.init(data: widget.resolved.data, state: widget.effectiveState, now: now)
    }

    public func with(item: JSONValue) -> CustomWidgetContext {
        var c = self
        c.item = item
        return c
    }

    /// A path such as `data.inbox.0.title`.
    public func lookup(_ path: String) -> JSONValue {
        let parts = path.split(separator: ".").map(String.init)
        guard let head = parts.first else { return .null }
        var cur: JSONValue
        switch head {
        case "data": cur = .object(data)
        case "state": cur = .object(state)
        case "item": cur = item ?? .null
        case "now": return .number(now.timeIntervalSince1970 * 1000)
        default: return .null
        }
        for p in parts.dropFirst() {
            switch cur {
            case .object(let o): cur = o[p] ?? .null
            case .array(let a): cur = Int(p).flatMap { a.indices.contains($0) ? a[$0] : nil } ?? .null
            default: return .null
            }
        }
        return cur
    }

    /// One `path | filter | filter` expression.
    public func evaluate(_ expression: String) -> JSONValue {
        let parts = expression.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let path = parts.first else { return .null }
        var v = lookup(path)
        for f in parts.dropFirst() { v = Self.filter(f, v, now: now) }
        return v
    }

    static func numbers(_ v: JSONValue) -> [Double] { v.array?.compactMap { $0.double ?? $0["y"]?.double } ?? [] }

    static func filter(_ name: String, _ v: JSONValue, now: Date) -> JSONValue {
        switch name {
        case "count":
            switch v {
            case .array(let a): return .number(Double(a.count))
            case .object(let o): return .number(Double(o.count))
            case .null: return .number(0)
            default: return v
            }
        case "first": return v.array?.first ?? .null
        case "last": return v.array?.last ?? .null
        case "max": return numbers(v).max().map { .number($0) } ?? .null
        case "min": return numbers(v).min().map { .number($0) } ?? .null
        case "sum": return .number(numbers(v).reduce(0, +))
        case "round": return v.double.map { .number($0.rounded()) } ?? v
        case "fixed1": return v.double.map { .string(String(format: "%.1f", $0)) } ?? v
        case "percent": return v.double.map { .string("\(Int(($0 * 100).rounded()))%") } ?? v
        case "upper": return .string(v.text.uppercased())
        case "lower": return .string(v.text.lowercased())
        case "not": return .bool(!v.isTruthy)
        case "deg": return v.double.map { .string("\(Int($0.rounded()))°") } ?? v
        case "weatherSymbol": return v.double.map { .string(CustomWidgetWeather.symbol(Int($0))) } ?? .string("cloud.sun.fill")
        case "weatherText": return v.double.map { .string(CustomWidgetWeather.text(Int($0))) } ?? .null
        case "hour":
            guard let d = CustomWidgetDates.date(v) else { return .null }
            return .string(d.formatted(.dateTime.hour()))
        case "days":
            guard let d = CustomWidgetDates.date(v) else { return .null }
            let cal = Calendar.current
            let n = cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: d)).day ?? 0
            return .number(Double(max(0, n)))
        default: return v
        }
    }

    /// A string with bindings: a lone binding keeps its type; otherwise text.
    public func resolve(_ value: JSONValue) -> JSONValue {
        guard case .string(let s) = value, s.contains("{{") else { return value }
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("{{"), trimmed.hasSuffix("}}"),
           trimmed.dropFirst(2).dropLast(2).range(of: "{{") == nil {
            return evaluate(String(trimmed.dropFirst(2).dropLast(2)))
        }
        var out = ""
        var rest = Substring(s)
        while let open = rest.range(of: "{{") {
            out += rest[..<open.lowerBound]
            let after = rest[open.upperBound...]
            guard let close = after.range(of: "}}") else { out += rest[open.lowerBound...]; rest = ""; break }
            out += evaluate(String(after[..<close.lowerBound])).text
            rest = after[close.upperBound...]
        }
        out += rest
        return .string(out)
    }

    public func text(_ value: JSONValue?) -> String { value.map { resolve($0).text } ?? "" }
}

/// Weather codes (WMO, as Open-Meteo returns them) to SF Symbols and words.
public enum CustomWidgetWeather {
    public static func symbol(_ code: Int) -> String {
        switch code {
        case 0: "sun.max.fill"
        case 1, 2: "cloud.sun.fill"
        case 3: "cloud.fill"
        case 45, 48: "cloud.fog.fill"
        case 51...57: "cloud.drizzle.fill"
        case 61...67, 80...82: "cloud.rain.fill"
        case 71...77, 85, 86: "cloud.snow.fill"
        case 95...99: "cloud.bolt.rain.fill"
        default: "cloud.sun.fill"
        }
    }

    public static func text(_ code: Int) -> String {
        switch code {
        case 0: "Clear"
        case 1: "Mostly clear"
        case 2: "Partly cloudy"
        case 3: "Cloudy"
        case 45, 48: "Fog"
        case 51...57: "Drizzle"
        case 61...67: "Rain"
        case 71...77: "Snow"
        case 80...82: "Showers"
        case 85, 86: "Snow showers"
        case 95...99: "Thunderstorm"
        default: "Fair"
        }
    }
}

public enum CustomWidgetDates {
    /// ISO 8601 (with or without fractional seconds), a date `yyyy-MM-dd`, or ms since 1970.
    public static func date(_ v: JSONValue) -> Date? {
        if let n = v.double, v.string == nil || Double(v.string ?? "") != nil {
            return Date(timeIntervalSince1970: n / 1000)
        }
        guard let s = v.string else { return nil }
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withFullDate]
        return iso.date(from: s)
    }
}

// MARK: - App Group cache

public enum CustomWidgetStore {
    public static let kind = "FondationCustomWidget"
    static let widgetsKey = "fondation.customWidgets.v1"
    static let baseURLKey = "fondation.customWidgets.daemonURL"
    static let templatesKey = "fondation.customWidgets.templates.v1"

    static var defaults: UserDefaults? { FondationWidgetStore.defaults }

    public static func read() -> [CustomWidget] {
        guard let d = defaults?.data(forKey: widgetsKey) else { return [] }
        return (try? JSONDecoder().decode([CustomWidget].self, from: d)) ?? []
    }

    /// Writes the list; false without an App Group or when nothing changed.
    @discardableResult
    public static func write(_ widgets: [CustomWidget]) -> Bool {
        guard let defaults, let data = try? JSONEncoder().encode(widgets) else { return false }
        if defaults.data(forKey: widgetsKey) == data { return false }
        defaults.set(data, forKey: widgetsKey)
        return true
    }

    public static func update(_ widget: CustomWidget) {
        var all = read()
        if let i = all.firstIndex(where: { $0.id == widget.id }) { all[i] = widget } else { all.append(widget) }
        write(all)
    }

    public static var daemonURL: URL? {
        get { defaults?.string(forKey: baseURLKey).flatMap(URL.init(string:)) }
        set { defaults?.set(newValue?.absoluteString, forKey: baseURLKey) }
    }

    public static func readTemplates() -> [CustomWidgetTemplate] {
        guard let d = defaults?.data(forKey: templatesKey) else { return [] }
        return (try? JSONDecoder().decode([CustomWidgetTemplate].self, from: d)) ?? []
    }

    public static func writeTemplates(_ list: [CustomWidgetTemplate]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        defaults?.set(data, forKey: templatesKey)
    }
}

// MARK: - Daemon client

public struct CustomWidgetClient: Sendable {
    public var baseURL: URL
    public init(baseURL: URL) { self.baseURL = baseURL }

    public struct Failure: Error, LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    struct ListBody: Decodable { var version: UInt64; var widgets: [CustomWidget] }
    struct TemplatesBody: Decodable { var templates: [CustomWidgetTemplate] }

    private func request(_ path: String, method: String = "GET", body: Data? = nil, timeout: TimeInterval = 15) async throws -> Data {
        var req = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: timeout)
        req.httpMethod = method
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await DaemonClient.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let obj = try? JSONDecoder().decode([String: JSONValue].self, from: data)
            let detail = obj?["errors"]?.array?.map(\.text).joined(separator: "\n") ?? obj?["error"]?.text ?? "HTTP \(code)"
            throw Failure(message: detail)
        }
        return data
    }

    public func list(timeout: TimeInterval = 15) async throws -> (version: UInt64, widgets: [CustomWidget]) {
        let b = try JSONDecoder().decode(ListBody.self, from: try await request("api/widgets", timeout: timeout))
        return (b.version, b.widgets)
    }

    public func templates() async throws -> [CustomWidgetTemplate] {
        try JSONDecoder().decode(TemplatesBody.self, from: try await request("api/widgets/templates")).templates
    }

    public func install(template: String) async throws -> CustomWidget {
        try JSONDecoder().decode(CustomWidget.self, from: try await request("api/widgets/templates/\(template)", method: "POST", timeout: 40))
    }

    public func run(action: String, widget: String) async throws -> CustomWidget {
        try JSONDecoder().decode(CustomWidget.self,
                                 from: try await request("api/widgets/\(widget)/actions/\(action)", method: "POST", timeout: 40))
    }

    public func refresh(widget: String) async throws -> CustomWidget {
        try JSONDecoder().decode(CustomWidget.self, from: try await request("api/widgets/\(widget)/refresh", method: "POST", timeout: 40))
    }

    public func delete(widget: String) async throws {
        _ = try await request("api/widgets/\(widget)", method: "DELETE")
    }
}
