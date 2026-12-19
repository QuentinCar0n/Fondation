import Charts
import FondationKit
import SwiftUI

// Page /usage de T3, parties "Daily cost" / "Hourly cost" (graphique par provider), "Totals",
// "Cost by type" / "Tokens by type", "Breakdown" (Model / Hour / Day), fenêtre d'un modèle
// (UsageModelDialog) et "Custom model prices" (UsagePriceOverrides).

/// Couleurs des providers de T3 (usageProviders).
enum UsageProviders {
    static func label(_ p: String) -> String {
        switch p {
        case "claude": "Claude Code"
        case "codex": "Codex"
        case "opencode": "OpenCode"
        case "cursor": "Grok Build"
        default: p.capitalized
        }
    }
    static func color(_ p: String, _ s: ColorScheme) -> Color {
        switch p {
        case "claude": T3.hex(0xD97757)
        case "opencode": T3.hex(0x5B9BBD)
        case "cursor": T3.hex(0x8B8B8B)
        default: AU.fg(s)
        }
    }
}

/// Un point du graphique : période ("AAAA-MM-JJ" ou "AAAA-MM-JJTHH"), provider, valeur.
struct UsagePoint: Identifiable {
    var id: String { period + provider }
    let period: String
    let provider: String
    let value: Double
}

enum UsageFormat {
    static func period(_ p: String, hourly: Bool) -> String {
        if hourly {
            // "2026-12-12T09" -> "9 AM" (heure locale).
            guard let d = date(p) else { return p }
            let f = DateFormatter(); f.dateFormat = "h a"
            return f.string(from: d)
        }
        guard let d = date(p) else { return p }
        let f = DateFormatter(); f.dateFormat = "MMM d"
        return f.string(from: d)
    }
    static func date(_ p: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        // Heures : clés UTC du daemon. Jours : jours locaux (paramètre `tz`), donc minuit local ;
        // lus en UTC, "2026-12-15" s'affichait "Dec 14" en Californie.
        f.timeZone = p.count > 10 ? TimeZone(identifier: "UTC") : TimeZone.current
        f.dateFormat = p.count > 10 ? "yyyy-MM-dd'T'HH" : "yyyy-MM-dd"
        return f.date(from: p)
    }
    static func percent(_ v: Double) -> String {
        if v > 0 && v < 0.001 { return "<0.1%" }
        return String(format: v >= 0.1 ? "%.0f%%" : "%.1f%%", v * 100)
    }
}

/// Graphique en aires et lignes par provider (UsageProviderChart de T3).
/// Axe X en dates (quelques graduations espacées, comme T3), animé à l'entrée et à chaque
/// changement de période ou de mesure.
struct UsageProviderChart: View {
    @Environment(\.colorScheme) private var scheme
    let points: [UsagePoint]
    let providers: [String]
    let metric: String
    let hourly: Bool
    /// 0 au premier affichage puis 1 : les courbes montent depuis l'axe.
    @State private var grow: Double = 0

    private struct Dated: Identifiable {
        var id: String { "\(provider)|\(date.timeIntervalSince1970)" }
        let date: Date
        let provider: String
        let value: Double
    }

    private var dated: [Dated] {
        points.compactMap { p in UsageFormat.date(p.period).map { Dated(date: $0, provider: p.provider, value: p.value * grow) } }
    }

    /// Signature des données : relance l'animation quand la série change.
    private var signature: String {
        "\(metric)|\(hourly)|\(points.count)|\(points.first?.period ?? "")|\(points.reduce(0) { $0 + $1.value })"
    }

    var body: some View {
        let unit: Calendar.Component = hourly ? .hour : .day
        Chart(dated) { p in
            AreaMark(x: .value("Period", p.date, unit: unit), y: .value("Value", p.value), stacking: .unstacked)
                .foregroundStyle(by: .value("Provider", UsageProviders.label(p.provider)))
                .opacity(0.12)
                .interpolationMethod(.monotone)
            LineMark(x: .value("Period", p.date, unit: unit), y: .value("Value", p.value))
                .foregroundStyle(by: .value("Provider", UsageProviders.label(p.provider)))
                .lineStyle(StrokeStyle(lineWidth: 2))
                .interpolationMethod(.monotone)
        }
        .chartForegroundStyleScale(domain: providers.map(UsageProviders.label), range: providers.map { UsageProviders.color($0, scheme) })
        .chartLegend(.hidden)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: hourly ? 6 : 5)) { v in
                AxisValueLabel(collisionResolution: .greedy) {
                    if let d = v.as(Date.self) { Text(Self.label(d, hourly: hourly)) }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { v in
                AxisGridLine().foregroundStyle(AU.hairline(scheme))
                AxisValueLabel {
                    if let n = v.as(Double.self) { Text(n == 0 ? "0" : metric == "cost" ? UsagePage.usd(n) : UsagePage.compact(UInt64(max(0, n)))) }
                }
            }
        }
        .frame(height: 220)
        .animation(.spring(duration: 0.25), value: signature)
        .animation(.easeOut(duration: 0.35), value: grow)
        .onAppear { grow = 1 }
        .accessibilityLabel(hourly ? (metric == "tokens" ? "Hourly processed tokens by provider" : "Hourly cost by provider")
                                   : (metric == "tokens" ? "Daily processed tokens by provider" : "Daily cost by provider"))
    }

    /// "Dec 9" ou "3 PM" (heure locale), comme les graduations de T3.
    static func label(_ d: Date, hourly: Bool) -> String {
        let f = DateFormatter()
        f.dateFormat = hourly ? "h a" : "MMM d"
        return f.string(from: d)
    }
}

/// Valeur d'une liste de définitions (Totals de T3) : libellé atténué, valeur 16 pt.
struct UsageStat: View {
    @Environment(\.colorScheme) private var scheme
    let label: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
            Text(value).font(.system(size: 16, weight: .medium).monospacedDigit()).foregroundStyle(AU.fg(scheme))
                .contentTransition(.numericText())
                .animation(.spring(duration: 0.25), value: value)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Barre segmentée "Cost by type" / "Tokens by type".
struct UsageTypeBar: View {
    @Environment(\.colorScheme) private var scheme
    let label: String
    let segments: [(String, Double, Double)] // (libellé, valeur, mélange de gris 0...1)
    let format: (Double) -> String

    var body: some View {
        let total = max(segments.reduce(0) { $0 + $1.1 }, 0.000_001)
        VStack(alignment: .leading, spacing: 10) {
            Text(label).font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
            GeometryReader { g in
                HStack(spacing: 2) {
                    ForEach(segments.filter { $0.1 > 0 }, id: \.0) { s in
                        Rectangle().fill(AU.fg(scheme).opacity(s.2)).frame(width: max(2, (g.size.width - 8) * s.1 / total))
                    }
                }
            }
            .frame(height: 8)
            .clipShape(Capsule())
            UsageFlow(spacing: 12, lineSpacing: 6) {
                ForEach(segments, id: \.0) { s in
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2).fill(AU.fg(scheme).opacity(s.2)).frame(width: 8, height: 8)
                        Text(s.0).font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                        Text(format(s.1)).font(.system(size: 12).monospacedDigit()).foregroundStyle(AU.fg(scheme))
                    }
                    // T3 : préfixe lecteur d'écran "Segment" devant chaque pastille de la légende.
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Segment \(s.0) \(format(s.1))")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    /// Segments de T3 : Input 60 %, Cache read 30 %, Cache write 72 %, Output 100 %.
    static func tokenSegments(input: Double, cacheRead: Double, cacheWrite: Double, output: Double) -> [(String, Double, Double)] {
        [("Input", input, 0.6), ("Cache read", cacheRead, 0.3), ("Cache write", cacheWrite, 0.72), ("Output", output, 1.0)]
    }
}

// MARK: Fenêtre d'un modèle

/// Fenêtre ouverte par une ligne de "Breakdown" (UsageModelDialog de T3).
struct UsageModelDialog: View {
    @Environment(\.colorScheme) private var scheme
    let model: ModelUsage
    let totalCost: Double
    let metric: String
    let onSetPrice: () -> Void
    let onClose: () -> Void

    private var unpriced: Bool { model.priceSource == "unpriced" }
    private var rates: [Double] { model.rates ?? [0, 0, 0, 0] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Circle().fill(UsageProviders.color(model.provider, scheme)).frame(width: 10, height: 10)
                        Text(model.model).font(.system(size: 18, weight: .semibold)).foregroundStyle(AU.fg(scheme))
                            .textSelection(.enabled)
                    }
                    Text(UsageProviders.label(model.provider) + (unpriced || totalCost <= 0 ? "" : " · \(UsageFormat.percent(model.costUsd / totalCost)) of cost"))
                        .font(.system(size: 13)).foregroundStyle(AU.muted(scheme))
                }
                Spacer()
                AUGhostIconButton(glyph: .x, size: 16, axLabel: "Close", action: onClose)
            }
            .padding(.bottom, 24)
            HStack(alignment: .top, spacing: 32) {
                UsageStat(label: "Cost", value: unpriced ? "Unpriced" : UsagePage.usd(model.costUsd))
                UsageStat(label: "Tokens", value: UsagePage.compact(model.totalTokens))
                if let per = perMillion { UsageStat(label: "Per 1M tokens", value: UsagePage.usd(per)) }
                if let hit = cacheHit { UsageStat(label: "Cache hit", value: UsageFormat.percent(hit)) }
                Spacer(minLength: 0)
            }
            .padding(.bottom, 28)
            HStack(alignment: .top, spacing: 40) {
                if !unpriced {
                    UsageTypeBar(label: "Cost by type", segments: UsageTypeBar.tokenSegments(
                        input: Double(model.inputTokens) * rates[0] / 1e6,
                        cacheRead: Double(model.cacheReadTokens) * rates[2] / 1e6,
                        cacheWrite: Double(model.cacheWriteTokens) * rates[3] / 1e6,
                        output: Double(model.outputTokens) * rates[1] / 1e6), format: UsagePage.usd)
                }
                UsageTypeBar(label: "Tokens by type", segments: UsageTypeBar.tokenSegments(
                    input: Double(model.inputTokens), cacheRead: Double(model.cacheReadTokens),
                    cacheWrite: Double(model.cacheWriteTokens), output: Double(model.outputTokens)),
                    format: { UsagePage.compact(UInt64($0)) })
            }
            if unpriced {
                HStack {
                    Text("\(UsagePage.compact(model.totalTokens)) tokens have no known price")
                        .font(.system(size: 13)).foregroundStyle(AU.muted(scheme))
                    Spacer()
                    Button(action: onSetPrice) {
                        Text("Set price").font(.system(size: 13, weight: .medium)).foregroundStyle(AU.fg(scheme))
                            .padding(.horizontal, 10).frame(height: 28).modifier(AUControlChrome())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Set price")
                }
                .padding(.top, 24)
            }
        }
        .padding(24)
        .frame(width: 720)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(T3.canvas(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(AU.hairline(scheme), lineWidth: 1))
    }

    private var perMillion: Double? {
        guard !unpriced, model.totalTokens > 0 else { return nil }
        return model.costUsd / Double(model.totalTokens) * 1e6
    }

    private var cacheHit: Double? {
        let denom = Double(model.inputTokens + model.cacheReadTokens + model.cacheWriteTokens)
        return denom == 0 ? nil : Double(model.cacheReadTokens) / denom
    }
}

// MARK: Prix personnalisés

/// Ligne éditable de "Custom model prices".
struct UsagePriceDraft: Identifiable, Equatable {
    var id: String
    var model: String
    var isNew: Bool
    var mapTo: String
    var rates: [String] // Input, Output, Cache read, Cache write ("" = automatique)
    var removed = false
}

/// Fenêtre "Custom model prices" (UsagePriceOverrides de T3).
struct UsagePricesDialog: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    /// Modèles connus (pour les prix automatiques affichés en indication).
    let knownModels: [ModelUsage]
    /// Modèle à ajouter dès l'ouverture ("Set price" d'un modèle sans prix).
    let prefillModel: String?
    let onClose: () -> Void

    @State private var saved: [ModelPrice] = []
    @State private var drafts: [UsagePriceDraft] = []
    @State private var loaded = false
    @State private var saving = false
    @State private var status: String?
    @State private var error: String?
    @State private var newCounter = 0

    static let rateLabels = ["Input", "Output", "Cache read", "Cache write"]
    /// Noms accessibles des cellules de prix (T3 "Input rate"...).
    static let rateFieldLabels = ["Input rate", "Output rate", "Cache read rate", "Cache write rate"]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Custom model prices").font(.system(size: 18, weight: .semibold)).foregroundStyle(AU.fg(scheme))
                    Text("Prices and mappings apply to all past and future usage on the environments you select.")
                        .font(.system(size: 13)).foregroundStyle(AU.muted(scheme))
                }
                Spacer()
                AUGhostIconButton(glyph: .x, size: 16, axLabel: "Close", action: onClose)
            }
            HStack(spacing: 8) {
                Text("Apply to").font(.system(size: 13)).foregroundStyle(AU.muted(scheme))
                Menu {
                    Toggle("All environments", isOn: .constant(true))
                    Toggle("This machine", isOn: .constant(true))
                } label: {
                    Text("All environments").font(.system(size: 13))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Apply to")
                Spacer()
                Text("USD / million tokens").font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
            }
            table
            Text("Blank cache rates use the input price. Enter 0 for free tokens. A mapped model\u{2019}s usage counts as the model it maps to.")
                .font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                .frame(maxWidth: .infinity, alignment: .leading)
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(T3.hex(0xF87171))
            }
            HStack(spacing: 8) {
                if let status { Text(status).font(.system(size: 12)).foregroundStyle(AU.muted(scheme)) }
                Spacer()
                if dirty {
                    dialogButton("Discard changes", primary: false, disabled: saving) { reset() }
                        .accessibilityLabel("Discard pending changes")
                }
                dialogButton(saving ? "Saving…" : "Save changes", primary: true, disabled: !dirty || saving) { Task { await save() } }
            }
        }
        .padding(24)
        .frame(width: 896)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(T3.canvas(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(AU.hairline(scheme), lineWidth: 1))
        .task { await load() }
    }

    private var table: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                header("Model ID").frame(width: 190, alignment: .leading)
                header("Map to").frame(width: 150, alignment: .leading)
                ForEach(Self.rateLabels, id: \.self) { header($0).frame(maxWidth: .infinity, alignment: .leading) }
                Button { addRow(model: "") } label: {
                    AUIcon(glyph: .plus, size: 14, color: AU.muted(scheme)).frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add model price")
                .frame(width: 28)
            }
            .padding(.horizontal, 12).frame(height: 36)
            let visible = drafts
            if visible.isEmpty {
                Rectangle().fill(AU.hairline(scheme)).frame(height: 1)
                Text("No custom prices or mappings. Add a row to set one.")
                    .font(.system(size: 13)).foregroundStyle(AU.muted(scheme)).frame(maxWidth: .infinity).padding(.vertical, 24)
            }
            ForEach(visible) { d in
                Rectangle().fill(AU.hairline(scheme)).frame(height: 1)
                row(d)
            }
        }
        .modifier(AUCardChrome())
    }

    private func header(_ t: String) -> some View {
        Text(t).font(.system(size: 12, weight: .medium)).foregroundStyle(AU.muted(scheme))
    }

    private func row(_ d: UsagePriceDraft) -> some View {
        let auto = automaticRates(d.mapTo.isEmpty ? d.model : d.mapTo)
        return HStack(spacing: 8) {
            Group {
                if d.isNew {
                    TextField("Model ID", text: binding(d.id, \.model))
                        .accessibilityLabel("New model ID")
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(d.model).strikethrough(d.removed).foregroundStyle(d.removed ? AU.muted(scheme) : AU.fg(scheme))
                        if d.removed {
                            Text("Automatic pricing after saving").font(.system(size: 11)).foregroundStyle(AU.muted(scheme))
                        }
                    }
                }
            }
            .font(.system(size: 13, design: .monospaced))
            .frame(width: 190, alignment: .leading)
            TextField("Optional", text: binding(d.id, \.mapTo))
                .font(.system(size: 13, design: .monospaced))
                .accessibilityLabel("Map \(d.model.isEmpty ? "new model" : d.model) to model")
                .frame(width: 150)
            ForEach(0..<4, id: \.self) { i in
                TextField(auto.map { String(format: "%.2f", $0[i]) } ?? "0.00", text: rateBinding(d.id, i))
                    .font(.system(size: 13, design: .monospaced))
                    .accessibilityLabel(Self.rateFieldLabels[i])
                    .help("\(Self.rateLabels[i]) rate for \(d.model.isEmpty ? "new model" : d.model)")
                    .frame(maxWidth: .infinity)
            }
            Button {
                // Un modèle vers lequel une autre ligne pointe garde son prix (T3 "{target} maps this model").
                if !d.removed, let mapper = drafts.first(where: { !$0.removed && $0.id != d.id && !d.model.isEmpty && $0.mapTo == d.model }) {
                    error = "\(mapper.model) maps this model. Remove it from \"Apply to\" or clear its mapping first."
                    return
                }
                error = nil
                if d.isNew { drafts.removeAll { $0.id == d.id } } else if let i = drafts.firstIndex(where: { $0.id == d.id }) { drafts[i].removed.toggle() }
            } label: {
                AUIcon(glyph: d.isNew ? .x : .trash, size: 14, color: AU.muted(scheme)).frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(d.isNew ? "Remove row" : (d.removed ? "Undo reset for \(d.model)" : "Reset price for \(d.model)"))
            .help(d.isNew ? "Remove row" : (d.removed ? "Undo reset" : "Reset to automatic"))
            .frame(width: 28)
        }
        .textFieldStyle(.roundedBorder)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .disabled(saving)
    }

    private func dialogButton(_ t: String, primary: Bool, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(.system(size: 13, weight: .medium)).foregroundStyle(primary ? .white : AU.fg(scheme))
                .padding(.horizontal, 12).frame(height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(primary ? AU.blue : Color.clear))
                .modifier(AUControlChrome())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .accessibilityLabel(t)
    }

    // MARK: État

    private func binding(_ id: String, _ kp: WritableKeyPath<UsagePriceDraft, String>) -> Binding<String> {
        Binding(get: { drafts.first { $0.id == id }?[keyPath: kp] ?? "" },
                set: { v in if let i = drafts.firstIndex(where: { $0.id == id }) { drafts[i][keyPath: kp] = v } })
    }

    private func rateBinding(_ id: String, _ k: Int) -> Binding<String> {
        Binding(get: { drafts.first { $0.id == id }?.rates[k] ?? "" },
                set: { v in
                    let ok = v.isEmpty || Double(v) != nil || v == "."
                    if ok, let i = drafts.firstIndex(where: { $0.id == id }) { drafts[i].rates[k] = v }
                })
    }

    private func automaticRates(_ model: String) -> [Double]? {
        knownModels.first { $0.model == model && $0.priceSource == "automatic" }?.rates
    }

    private var asPrices: [ModelPrice] {
        drafts.filter { !$0.removed && !$0.model.trimmingCharacters(in: .whitespaces).isEmpty || $0.isNew }.map { d in
            ModelPrice(modelId: d.model.trimmingCharacters(in: .whitespaces),
                       mapTo: d.mapTo.isEmpty ? nil : d.mapTo,
                       input: Double(d.rates[0]), output: Double(d.rates[1]),
                       cacheRead: Double(d.rates[2]), cacheWrite: Double(d.rates[3]))
        }
    }

    private var dirty: Bool { asPrices != saved }

    private func fmt(_ v: Double?) -> String { v.map { String(format: "%g", $0) } ?? "" }

    private func reset() {
        drafts = saved.map { p in
            UsagePriceDraft(id: p.modelId, model: p.modelId, isNew: false, mapTo: p.mapTo ?? "",
                            rates: [fmt(p.input), fmt(p.output), fmt(p.cacheRead), fmt(p.cacheWrite)])
        }
        error = nil
    }

    private func addRow(model: String) {
        newCounter += 1
        drafts.append(UsagePriceDraft(id: "new:\(newCounter)", model: model, isNew: true, mapTo: "", rates: ["", "", "", ""]))
    }

    private func load() async {
        guard !loaded else { return }
        loaded = true
        saved = (try? await store.fetchModelPrices()) ?? []
        reset()
        if let m = prefillModel, !saved.contains(where: { $0.modelId == m }) { addRow(model: m) }
    }

    private func save() async {
        saving = true; status = "Saving…"; error = nil
        defer { saving = false }
        do {
            saved = try await store.saveModelPrices(asPrices)
            reset()
            status = "Saved"
        } catch let e as ActivityAPIError {
            status = "Not saved · "
            error = e.message
        } catch {
            status = "Could not save. Try again."
        }
    }
}

extension AUGlyph {
    /// lucide "badge-dollar-sign" simplifié : entrée "Model prices" du menu des environnements.
    static let usagePrice = AUGlyph(elements: ["M12 2v20", "M17 5H9.5a3.5 3.5 0 0 0 0 7h5a3.5 3.5 0 0 1 0 7H6"])
}

/// Disposition en ligne qui passe à la ligne (légendes de T3).
struct UsageFlow: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineH: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > maxW { y += lineH + lineSpacing; x = 0; lineH = 0 }
            x += s.width + spacing; lineH = max(lineH, s.height); widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, maxW), height: y + lineH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > bounds.maxX { y += lineH + lineSpacing; x = bounds.minX; lineH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing; lineH = max(lineH, s.height)
        }
    }
}

/// En-tête du tableau "Breakdown" par modèle : #, Model, Cost, Share, Tokens.
struct UsageModelHeader: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 0) {
            cell("#").frame(width: 24, alignment: .leading)
            cell("Model").frame(maxWidth: .infinity, alignment: .leading)
            cell("Cost").frame(width: 110, alignment: .trailing)
            cell("Share").frame(width: 70, alignment: .trailing)
            cell("Tokens").frame(width: 70, alignment: .trailing)
        }
        .padding(.horizontal, 8).frame(height: 32)
    }
    private func cell(_ t: String) -> some View {
        Text(t).font(.system(size: 12, weight: .medium)).foregroundStyle(AU.muted(scheme))
    }
}

/// Ligne du tableau par modèle : icône, nom, barre de part, coût, part, tokens. Clic : fenêtre du modèle.
struct UsageModelRow: View {
    @Environment(\.colorScheme) private var scheme
    let index: Int
    let model: ModelUsage
    let title: String
    let cost: String
    let share: String
    let tokens: String
    let bar: Double?
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Text("\(index)").font(.system(size: 12).monospacedDigit()).foregroundStyle(AU.muted(scheme)).frame(width: 24, alignment: .leading)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "asterisk").font(.system(size: 11, weight: .bold))
                            .foregroundStyle(UsageProviders.color(model.provider == "claude" ? "claude" : "other", scheme))
                        Text(title).font(.system(size: 13)).foregroundStyle(AU.fg(scheme)).lineLimit(1)
                    }
                    if let bar {
                        GeometryReader { g in
                            Capsule().fill(UsageProviders.color("claude", scheme)).frame(width: max(8, min(192, g.size.width) * bar), height: 2)
                        }
                        .frame(maxWidth: 192).frame(height: 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(cost).font(.system(size: 13).monospacedDigit()).foregroundStyle(cost == "Unpriced" ? AU.muted(scheme) : AU.fg(scheme))
                    .frame(width: 110, alignment: .trailing)
                Text(share).font(.system(size: 13).monospacedDigit()).foregroundStyle(AU.muted(scheme)).frame(width: 70, alignment: .trailing)
                Text(tokens).font(.system(size: 13).monospacedDigit()).foregroundStyle(AU.muted(scheme)).frame(width: 70, alignment: .trailing)
            }
            .padding(.horizontal, 8).padding(.vertical, 10)
            .background(hover ? Color.primary.opacity(scheme == .dark ? 0.03 : 0.035) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel(model.model)
    }
}
