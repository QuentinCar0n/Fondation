import Charts
import Observation
import SwiftUI

/// Values of a declarative form, as text (what `action.invoke {values}` carries).
@MainActor
@Observable
public final class DeclarativeFormModel {
    public var values: [String: String]

    public init(fields: [UINodeField]) {
        var v: [String: String] = [:]
        for f in fields { v[f.id] = f.value ?? (f.kind == .toggle ? "false" : "") }
        values = v
    }

    public func binding(_ id: String) -> Binding<String> {
        Binding(get: { self.values[id] ?? "" }, set: { self.values[id] = $0 })
    }

    public func toggle(_ id: String) -> Binding<Bool> {
        Binding(get: { self.values[id] == "true" }, set: { self.values[id] = $0 ? "true" : "false" })
    }

    /// Sends the form's action with every field's value.
    public func submit(_ action: UINodeAction, _ onAction: (String, [String: String]) -> Void) {
        onAction(action.id, values)
    }
}

/// Native rendering of a declarative node tree. Accessibility ids: `fd.declarative.<kind>`,
/// buttons `fd.declarative.button.<action id>`.
public struct DeclarativeView: View {
    let node: UINode
    let onAction: (String, [String: String]) -> Void

    public init(node: UINode, onAction: @escaping (String, [String: String]) -> Void) {
        self.node = node
        self.onAction = onAction
    }

    public var body: some View {
        NodeView(node: node, onAction: onAction)
    }
}

private struct NodeView: View {
    let node: UINode
    let onAction: (String, [String: String]) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        switch node {
        case let .text(text, style):
            Text(text)
                .font(Self.font(style))
                .foregroundStyle(style == "secondary" ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("fd.declarative.text")
                .accessibilityValue(text)
        case let .list(items):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    NodeView(node: item, onAction: onAction)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("fd.declarative.list")
        case let .form(id, fields, submit):
            DeclarativeFormView(id: id, fields: fields, submit: submit, onAction: onAction)
        case let .button(title, action, role):
            button(title, action, role)
        case let .timeChart(series, unit):
            DeclarativeChart(series: series, unit: unit)
        case let .gauge(g):
            if g.style == "ring" { DeclarativeRing(gauge: g) } else { linear(g) }
        case let .tabs(tabs):
            DeclarativeTabs(tabs: tabs) { NodeView(node: $0, onAction: onAction) }
        case let .section(title, trailing, child):
            DeclarativeSection(title: title, trailing: trailing) { NodeView(node: child, onAction: onAction) }
        case let .stackedBars(bars):
            DeclarativeBars(bars: bars)
        case let .meterList(rows):
            DeclarativeMeters(rows: rows)
        case let .table(columns, rows):
            DeclarativeTable(columns: columns, rows: rows)
        case let .image(url, alt):
            AsyncImage(url: URL(string: url)) { image in
                image.resizable().scaledToFit()
            } placeholder: {
                Color.secondary.opacity(0.08)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityLabel(alt)
            .accessibilityIdentifier("fd.declarative.image")
        case let .videoStream(url, _):
            DeclarativeVideo(url: url)
        case let .approvalCard(requestId):
            ApprovalCard(subject: .command, message: "An extension asks for your approval.", disabled: false) { answer in
                onAction("approval.answer", ["request_id": requestId, "verb": answer.verb.rawValue, "feedback": answer.feedback ?? ""])
            }
            .accessibilityIdentifier("fd.declarative.approval")
        case let .stack(axis, children):
            // Side by side becomes one column at the accessibility text sizes.
            if axis == .horizontal && !typeSize.isAccessibilitySize {
                HStack(alignment: .center, spacing: children.contains(where: \.isRing) ? 20 : 8) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, c in NodeView(node: c, onAction: onAction) }
                }
            } else {
                VStack(alignment: .leading, spacing: children.contains(where: \.isSection) ? DataMetrics.gridSpacing : 8) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, c in NodeView(node: c, onAction: onAction) }
                }
            }
        case .unknown:
            DeclarativeUnknown()
        }
    }

    private func linear(_ g: UINodeGauge) -> some View {
        Gauge(value: Swift.min(Swift.max(g.value, g.min), g.max), in: g.min...Swift.max(g.max, g.min + .ulpOfOne)) {
            Text(g.label)
        }
        .tint(g.tone == .primary ? FStyle.accent(scheme) : g.tone.hue.mark(scheme))
        .accessibilityIdentifier("fd.declarative.gauge")
    }

    @ViewBuilder
    private func button(_ title: String, _ action: UINodeAction, _ role: String?) -> some View {
        let id = "fd.declarative.button.\(action.id)"
        if role == "destructive" {
            Button(title, role: .destructive) { onAction(action.id, [:]) }
                .buttonStyle(.bordered)
                .accessibilityIdentifier(id)
        } else if role == "secondary" {
            Button(title) { onAction(action.id, [:]) }
                .buttonStyle(.bordered)
                .accessibilityIdentifier(id)
        } else {
            Button(title) { onAction(action.id, [:]) }
                .fAccentProminentButton()
                .accessibilityIdentifier(id)
        }
    }

    static func font(_ style: String?) -> Font {
        switch style {
        case "title": .title3.weight(.semibold)
        case "headline": .headline
        case "caption", "secondary": .caption
        case "mono": .body.monospaced()
        default: .body
        }
    }
}

private extension UINode {
    var isSection: Bool { if case .section = self { true } else { false } }
    var isRing: Bool { if case let .gauge(g) = self { g.style == "ring" } else { false } }
}

/// Placeholder for a node this app version cannot draw.
struct DeclarativeUnknown: View {
    var body: some View {
        Label("Not supported in this version", systemImage: "questionmark.square.dashed")
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("fd.declarative.unknown")
    }
}

private struct DeclarativeFormView: View {
    let id: String
    let fields: [UINodeField]
    let submit: UINodeAction
    let onAction: (String, [String: String]) -> Void
    @State private var model: DeclarativeFormModel

    init(id: String, fields: [UINodeField], submit: UINodeAction, onAction: @escaping (String, [String: String]) -> Void) {
        self.id = id
        self.fields = fields
        self.submit = submit
        self.onAction = onAction
        _model = State(initialValue: DeclarativeFormModel(fields: fields))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(fields) { f in
                switch f.kind {
                case .toggle:
                    Toggle(f.label, isOn: model.toggle(f.id))
                        .accessibilityIdentifier("fd.declarative.field.\(f.id)")
                case .number:
                    LabeledContent(f.label) {
                        TextField(f.placeholder ?? "", text: model.binding(f.id))
                            .multilineTextAlignment(.trailing)
                            #if os(iOS)
                            .keyboardType(.decimalPad)
                            #endif
                    }
                    .accessibilityIdentifier("fd.declarative.field.\(f.id)")
                case .text, .unknown:
                    TextField(f.label, text: model.binding(f.id), prompt: f.placeholder.map { Text($0) })
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("fd.declarative.field.\(f.id)")
                }
            }
            HStack {
                Spacer()
                Button("Save") { model.submit(submit, onAction) }
                    .fAccentProminentButton()
                    .accessibilityIdentifier("fd.declarative.button.\(submit.id)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.declarative.form.\(id)")
    }
}

private struct DeclarativeChart: View {
    let series: [UINodeSeries]
    let unit: String?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Chart {
            ForEach(series, id: \.name) { s in
                ForEach(Array(s.points.enumerated()), id: \.offset) { _, p in
                    LineMark(x: .value("Time", Date(timeIntervalSince1970: Double(p.t) / 1000)),
                             y: .value(unit ?? "Value", p.v))
                        .foregroundStyle(by: .value("Series", s.name))
                }
            }
        }
        .chartForegroundStyleScale(range: [FStyle.accent(scheme), Color.orange, Color.teal, Color.pink])
        .chartLegend(series.count > 1 ? .visible : .hidden)
        .frame(minHeight: 140)
        .accessibilityIdentifier("fd.declarative.chart")
    }
}

private struct DeclarativeTable: View {
    let columns: [String]
    let rows: [[String]]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            GridRow {
                ForEach(Array(columns.enumerated()), id: \.offset) { _, c in
                    Text(c).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
            }
            Divider()
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                        Text(cell).font(.callout).lineLimit(2)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.declarative.table")
    }
}

private struct DeclarativeVideo: View {
    let url: String

    var body: some View {
        if let u = URL(string: url), let renderer = ContributionRegistry.shared.videoRenderer {
            renderer.makeView(url: u)
                .accessibilityIdentifier("fd.declarative.video")
        } else {
            Label("Video unavailable", systemImage: "video.slash")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 120)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityIdentifier("fd.declarative.video")
        }
    }
}
