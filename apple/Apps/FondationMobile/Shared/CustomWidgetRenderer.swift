import AppIntents
import Charts
import FondationWidgetCore
import SwiftUI
import UIKit
import WidgetKit

// Generic renderer of Fondation widget spec v1 (crates/fondation-remote/src/widgets/spec.md). Compiled into
// the widget extension (Home Screen) and the app (gallery and "My widgets" previews), so both draw a widget
// the same way. Buttons run CustomWidgetActionIntent; `open` actions and `link` nodes open their URL.
// Look: CustomWidgetTheme.swift (themes, texture). Tinted and clear Home Screens: nodes in the tint, and
// nodes marked `accentable`, join the accent group; the system removes the ground.

/// Everything a node needs besides itself.
struct CWEnv {
    var widgetId: String
    var family: String
    var context: CustomWidgetContext
    var look: CWLook
    var actions: [String: JSONValue]
    /// Buttons act (false in thumbnails, where a tap opens the widget instead).
    var interactive: Bool = true
    /// Tinted or clear Home Screen: no ground, one color, hierarchy by opacity.
    var accented: Bool = false
}

enum CWColor {
    static func hex(_ s: String) -> UIColor? {
        var h = s.trimmingCharacters(in: .whitespaces)
        guard h.hasPrefix("#") else { return nil }
        h.removeFirst()
        guard h.count == 6 || h.count == 8, let v = UInt64(h, radix: 16) else { return nil }
        if h.count == 8 {
            return UIColor(red: CGFloat((v >> 24) & 0xFF) / 255, green: CGFloat((v >> 16) & 0xFF) / 255,
                           blue: CGFloat((v >> 8) & 0xFF) / 255, alpha: CGFloat(v & 0xFF) / 255)
        }
        return UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                       blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    static func system(_ s: String) -> UIColor? {
        switch s {
        case "background": .systemBackground
        case "secondaryBackground": .secondarySystemBackground
        case "separator": .separator
        case "red": .systemRed
        case "orange": .systemOrange
        case "yellow": .systemYellow
        case "green": .systemGreen
        case "mint": .systemMint
        case "teal": .systemTeal
        case "cyan": .systemCyan
        case "blue": .systemBlue
        case "indigo": .systemIndigo
        case "purple": .systemPurple
        case "pink": .systemPink
        case "brown": .systemBrown
        case "gray": .systemGray
        case "white": .white
        case "black": .black
        case "clear": .clear
        default: nil
        }
    }

    static func uiColor(_ v: JSONValue?, look: CWLook, depth: Int = 0) -> UIColor? {
        guard let v, depth < 4 else { return nil }
        switch v {
        case .object(let o):
            if let stops = o["linear"]?.array, let first = stops.first { return uiColor(first, look: look, depth: depth + 1) }
            guard let light = uiColor(o["light"], look: look, depth: depth + 1),
                  let dark = uiColor(o["dark"], look: look, depth: depth + 1) else { return nil }
            return UIColor { $0.userInterfaceStyle == .dark ? dark : light }
        case .string(let s):
            if let c = hex(s) { return c }
            if depth < 3, let c = look.named(s) { return c }
            return system(s)
        default: return nil
        }
    }

    static func color(_ v: JSONValue?, look: CWLook) -> Color? {
        uiColor(v, look: look).map(Color.init(uiColor:))
    }

    /// A fill: a color or `{ linear: [stops], from, to }`.
    static func fill(_ v: JSONValue, look: CWLook) -> AnyView? {
        if let o = v.object, let stops = o["linear"]?.array {
            let colors = stops.compactMap { color($0, look: look) }
            guard colors.count >= 2 else { return nil }
            return AnyView(Rectangle().fill(LinearGradient(colors: colors, startPoint: point(o["from"]?.string, .top),
                                                           endPoint: point(o["to"]?.string, .bottom))))
        }
        return color(v, look: look).map { AnyView(Rectangle().fill($0)) }
    }

    static func point(_ s: String?, _ d: UnitPoint) -> UnitPoint {
        switch s {
        case "top": .top
        case "bottom": .bottom
        case "leading": .leading
        case "trailing": .trailing
        case "topLeading": .topLeading
        case "topTrailing": .topTrailing
        case "bottomLeading": .bottomLeading
        case "bottomTrailing": .bottomTrailing
        default: d
        }
    }
}

enum CWFont {
    static func weight(_ s: String?) -> Font.Weight? {
        switch s {
        case "ultraLight": .ultraLight
        case "thin": .thin
        case "light": .light
        case "regular": .regular
        case "medium": .medium
        case "semibold": .semibold
        case "bold": .bold
        case "heavy": .heavy
        case "black": .black
        default: nil
        }
    }

    static func design(_ s: String?) -> Font.Design {
        switch s {
        case "rounded": .rounded
        case "monospaced": .monospaced
        case "serif": .serif
        default: .default
        }
    }

    static func style(_ s: String) -> Font.TextStyle? {
        switch s {
        case "largeTitle": .largeTitle
        case "title": .title
        case "title2": .title2
        case "title3": .title3
        case "headline": .headline
        case "subheadline": .subheadline
        case "body": .body
        case "callout": .callout
        case "footnote": .footnote
        case "caption": .caption
        case "caption2": .caption2
        default: nil
        }
    }

    static func font(_ o: [String: JSONValue]) -> Font? {
        let w = weight(o["weight"]?.string)
        let d = design(o["design"]?.string)
        if let size = o["font"]?.double { return .system(size: size, weight: w ?? .regular, design: d) }
        if let name = o["font"]?.string, let st = style(name) { return .system(st, design: d, weight: w) }
        if w != nil || o["design"] != nil { return .system(size: 15, weight: w ?? .regular, design: d) }
        return nil
    }
}

enum CWAlign {
    static func horizontal(_ s: String?) -> HorizontalAlignment {
        switch s { case "center": .center; case "trailing": .trailing; default: .leading }
    }

    static func vertical(_ s: String?) -> VerticalAlignment {
        switch s {
        case "top": .top
        case "bottom": .bottom
        case "firstTextBaseline": .firstTextBaseline
        case "lastTextBaseline": .lastTextBaseline
        default: .center
        }
    }

    static func frame(_ s: String?, default d: Alignment = .center) -> Alignment {
        switch s {
        case "leading": .leading
        case "trailing": .trailing
        case "top": .top
        case "bottom": .bottom
        case "topLeading": .topLeading
        case "topTrailing": .topTrailing
        case "bottomLeading": .bottomLeading
        case "bottomTrailing": .bottomTrailing
        case "center": .center
        default: d
        }
    }
}

/// One node and its children.
struct CWNode: View {
    let node: JSONValue
    let env: CWEnv

    private var o: [String: JSONValue] { node.object ?? [:] }
    private var ctx: CustomWidgetContext { env.context }
    private var type: String { o["type"]?.string ?? "" }

    private func value(_ key: String) -> JSONValue? { o[key].map(ctx.resolve) }
    private func num(_ key: String) -> Double? { value(key)?.double }
    private func str(_ key: String) -> String? { value(key).map(\.text) }
    private func color(_ key: String) -> Color? { value(key).flatMap { CWColor.color($0, look: env.look) } }
    private var tint: Color { CWColor.color(.string("tint"), look: env.look) ?? .accentColor }

    var body: some View {
        if shown { decorated(content) }
    }

    private var shown: Bool {
        if let w = o["when"], !ctx.resolve(w).isTruthy { return false }
        if let u = o["unless"], ctx.resolve(u).isTruthy { return false }
        return true
    }

    private var children: [JSONValue] { o["children"]?.array ?? [] }

    @ViewBuilder private var stackChildren: some View {
        ForEach(Array(children.enumerated()), id: \.offset) { _, c in CWNode(node: c, env: env) }
    }

    private var content: AnyView {
        switch type {
        case "vstack":
            return AnyView(VStack(alignment: CWAlign.horizontal(o["align"]?.string), spacing: num("spacing").map { CGFloat($0) }) { stackChildren })
        case "hstack":
            return AnyView(HStack(alignment: CWAlign.vertical(o["align"]?.string), spacing: num("spacing").map { CGFloat($0) }) { stackChildren })
        case "zstack":
            return AnyView(ZStack(alignment: CWAlign.frame(o["align"]?.string)) { stackChildren })
        case "spacer":
            return AnyView(Spacer(minLength: num("minLength").map { CGFloat($0) } ?? 0))
        case "divider":
            return AnyView(Rectangle().fill(CWColor.color(.string("surface"), look: env.look) ?? Color.secondary.opacity(0.2)).frame(height: 1))
        case "text":
            return AnyView(textView)
        case "symbol":
            return AnyView(symbolView)
        case "date":
            return AnyView(dateView)
        case "gauge":
            return AnyView(gaugeView)
        case "progress", "bar":
            return AnyView(CWBar(value: num("value") ?? 0, total: num("total") ?? 1, height: CGFloat(num("height") ?? 6),
                                 fill: color("color") ?? tint,
                                 track: color("track") ?? CWColor.color(.string("surface"), look: env.look) ?? .secondary.opacity(0.2)))
        case "ring":
            return AnyView(CWRing(value: num("value") ?? 0, total: num("total") ?? 1, lineWidth: CGFloat(num("lineWidth") ?? 8),
                                  fill: color("color") ?? tint,
                                  track: color("track") ?? CWColor.color(.string("surface"), look: env.look) ?? .secondary.opacity(0.2),
                                  accented: env.accented) {
                VStack(spacing: 0) { stackChildren }
            })
        case "clock":
            return AnyView(CWClock(date: ctx.now, timeZone: str("timeZone").flatMap(TimeZone.init(identifier:)) ?? .current,
                                   ink: CWColor.color(.string("ink"), look: env.look) ?? .primary,
                                   tint: color("color") ?? tint,
                                   surface: CWColor.color(.string("surface"), look: env.look) ?? .secondary.opacity(0.15)))
        case "chart":
            return AnyView(CWChart(o: o, env: env))
        case "shape":
            return AnyView(shapeView)
        case "button":
            return AnyView(buttonView)
        case "link":
            let url = URL(string: str("url") ?? "")
            let label = VStack(alignment: CWAlign.horizontal(o["align"]?.string), spacing: num("spacing").map { CGFloat($0) } ?? 0) { stackChildren }
            if let url, env.interactive { return AnyView(Link(destination: url) { label }) }
            return AnyView(label)
        case "list":
            return AnyView(listView)
        default:
            return AnyView(EmptyView())
        }
    }

    private var textView: some View {
        let t = Text(str("text") ?? "")
        if o["monospacedDigit"]?.isTruthy == true { return AnyView(t.contentTransition(.numericText())) }
        return AnyView(t)
    }

    @ViewBuilder private var symbolView: some View {
        let img = Image(systemName: str("name") ?? "questionmark")
        switch str("rendering") {
        case "multicolor":
            img.symbolRenderingMode(.multicolor)
        case "hierarchical":
            img.symbolRenderingMode(.hierarchical)
        case "palette":
            let p = (o["palette"]?.array ?? []).compactMap { CWColor.color(ctx.resolve($0), look: env.look) }
            img.symbolRenderingMode(.palette)
                .foregroundStyle(p.first ?? tint, p.count > 1 ? p[1] : tint.opacity(0.5), p.count > 2 ? p[2] : tint.opacity(0.3))
        default:
            img
        }
    }

    private var dateView: some View {
        let raw = o["date"].map(ctx.resolve) ?? .null
        let date = raw.string == "now" ? ctx.now : (CustomWidgetDates.date(raw) ?? ctx.now)
        let tz = str("timeZone").flatMap(TimeZone.init(identifier:)) ?? .current
        let text: Text = switch str("style") ?? "time" {
        case "relative": Text(date, style: .relative)
        case "timer": Text(date, style: .timer)
        case "offset": Text(date, style: .offset)
        case "date": Text(date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: tz)))
        case "weekday": Text(date.formatted(Date.FormatStyle(timeZone: tz).weekday(.wide)))
        case "dayMonth": Text(date.formatted(Date.FormatStyle(timeZone: tz).weekday(.abbreviated).month(.abbreviated).day()))
        case "hour": Text(date.formatted(Date.FormatStyle(timeZone: tz).hour()))
        default:
            // "10:42" with the period small and apart ("PM") when the locale uses one.
            Text(date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: tz)))
        }
        return text
    }

    @ViewBuilder private var gaugeView: some View {
        let lo = num("min") ?? 0
        let hi = max(num("max") ?? 1, lo + 0.0001)
        let v = min(max(num("value") ?? 0, lo), hi)
        let label = str("label") ?? ""
        let c = color("color") ?? tint
        if str("style") == "linear" {
            Gauge(value: v, in: lo...hi) { EmptyView() } currentValueLabel: { Text(label) }
                .gaugeStyle(.linearCapacity).tint(c)
        } else {
            CWRing(value: v - lo, total: hi - lo, lineWidth: 7, fill: c,
                   track: CWColor.color(.string("surface"), look: env.look) ?? .secondary.opacity(0.2), accented: env.accented) {
                Text(label).font(.system(size: 17, weight: .semibold, design: .rounded)).monospacedDigit()
            }
            .frame(width: 64, height: 64)
        }
    }

    @ViewBuilder private var shapeView: some View {
        let fill = color("fill") ?? tint
        switch str("shape") ?? "rectangle" {
        case "circle": Circle().fill(fill)
        case "capsule": Capsule().fill(fill)
        case "roundedRectangle": RoundedRectangle(cornerRadius: CGFloat(num("cornerRadius") ?? 8), style: .continuous).fill(fill)
        default: Rectangle().fill(fill)
        }
    }

    @ViewBuilder private var buttonView: some View {
        let name = str("action") ?? ""
        let action = env.actions[name]
        let c = color("tint") ?? tint
        let onTint = CWColor.color(.string("onTint"), look: env.look) ?? .white
        let full = o["maxWidth"]?.string == "infinity"
        let label = HStack(spacing: 6) {
            if let s = str("symbol") { Image(systemName: s).fontWeight(.semibold) }
            if let l = str("label"), !l.isEmpty { Text(l).lineLimit(1) }
        }
        .frame(maxWidth: full ? .infinity : nil)
        .accessibilityLabel(str("accessibilityLabel") ?? str("label") ?? name)
        let styled: AnyView = {
            switch str("style") ?? "plain" {
            case "prominent":
                return AnyView(label.font(.system(size: 15, weight: .semibold)).padding(.horizontal, 16)
                    .frame(maxHeight: .infinity)
                    .foregroundStyle(env.accented ? Color.primary : onTint)
                    .background(env.accented ? Color.primary.opacity(0.18) : c, in: Capsule()))
            case "bordered":
                return AnyView(label.font(.system(size: 15, weight: .semibold)).padding(.horizontal, 16)
                    .frame(maxHeight: .infinity)
                    .foregroundStyle(c)
                    .background(c.opacity(0.18), in: Capsule()))
            case "circle":
                return AnyView(label.font(.system(size: 15, weight: .semibold)).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(CWColor.color(.string("surface"), look: env.look) ?? .secondary.opacity(0.2), in: Circle()))
            default:
                return AnyView(label.frame(maxHeight: .infinity).contentShape(Rectangle()))
            }
        }()
        if !env.interactive {
            styled
        } else if action?["kind"]?.string == "open", let url = URL(string: ctx.text(action?["url"])) {
            Link(destination: url) { styled }
        } else {
            Button(intent: CustomWidgetActionIntent(widgetId: env.widgetId, action: name)) { styled }.buttonStyle(.plain)
        }
    }

    @ViewBuilder private var listView: some View {
        let items = value("items")?.array ?? []
        let limit: Int = {
            if let n = num("limit") { return max(1, Int(n)) }
            if let per = o["limit"]?.object, let n = per[env.family]?.double { return max(1, Int(n)) }
            return env.family == "small" ? 2 : env.family == "medium" ? 3 : 6
        }()
        let pages = max(1, Int((Double(items.count) / Double(limit)).rounded(.up)))
        let id = str("id") ?? ""
        let page = ((Int(ctx.state["page.\(id)"]?.double ?? 0) % pages) + pages) % pages
        let shown = Array(items.dropFirst(page * limit).prefix(limit))
        if shown.isEmpty {
            Text(str("empty") ?? "Nothing here").foregroundStyle(CWColor.color(.string("ink2"), look: env.look) ?? .secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: num("spacing").map { CGFloat($0) } ?? 4) {
                ForEach(Array(shown.enumerated()), id: \.offset) { i, it in
                    if i > 0, o["dividers"]?.isTruthy == true {
                        Rectangle().fill(CWColor.color(.string("surface"), look: env.look) ?? .secondary.opacity(0.2)).frame(height: 1)
                    }
                    if let item = o["item"] {
                        CWNode(node: item, env: { var e = env; e.context = ctx.with(item: it); return e }())
                    }
                }
            }
        }
    }

    private func decorated(_ v: AnyView) -> some View {
        var view = v
        if let f = CWFont.font(o) { view = AnyView(view.font(f)) }
        if let n = num("tracking") { view = AnyView(view.tracking(CGFloat(n))) }
        if type != "shape", let c = color("color") { view = AnyView(view.foregroundStyle(c)) }
        if let n = num("lineLimit") { view = AnyView(view.lineLimit(Int(n))) }
        if let n = num("minScale") { view = AnyView(view.minimumScaleFactor(CGFloat(n))) }
        if o["monospacedDigit"]?.isTruthy == true { view = AnyView(view.monospacedDigit()) }
        switch str("textCase") {
        case "uppercase": view = AnyView(view.textCase(.uppercase))
        case "lowercase": view = AnyView(view.textCase(.lowercase))
        default: break
        }
        switch str("textAlign") {
        case "center": view = AnyView(view.multilineTextAlignment(.center))
        case "trailing": view = AnyView(view.multilineTextAlignment(.trailing))
        default: break
        }
        if let p = o["padding"] {
            if let n = ctx.resolve(p).double {
                view = AnyView(view.padding(CGFloat(n)))
            } else if let po = p.object {
                let h = po["horizontal"]?.double, vv = po["vertical"]?.double
                let insets = EdgeInsets(top: CGFloat(po["top"]?.double ?? vv ?? 0), leading: CGFloat(po["leading"]?.double ?? h ?? 0),
                                        bottom: CGFloat(po["bottom"]?.double ?? vv ?? 0), trailing: CGFloat(po["trailing"]?.double ?? h ?? 0))
                view = AnyView(view.padding(insets))
            }
        }
        let align = CWAlign.frame(str("frameAlign"))
        if num("width") != nil || num("height") != nil {
            view = AnyView(view.frame(width: num("width").map { CGFloat($0) }, height: num("height").map { CGFloat($0) }, alignment: align))
        }
        let maxW: CGFloat? = o["maxWidth"]?.string == "infinity" ? .infinity : num("maxWidth").map { CGFloat($0) }
        let maxH: CGFloat? = o["maxHeight"]?.string == "infinity" ? .infinity : num("maxHeight").map { CGFloat($0) }
        if maxW != nil || maxH != nil { view = AnyView(view.frame(maxWidth: maxW, maxHeight: maxH, alignment: align)) }
        if let bgv = o["background"], !env.accented || o["accentable"]?.isTruthy == true {
            let r = CGFloat(num("cornerRadius") ?? 0)
            if let fill = CWColor.fill(ctx.resolve(bgv), look: env.look) {
                view = AnyView(view.background(fill.clipShape(RoundedRectangle(cornerRadius: r, style: .continuous))))
            }
        } else if let bgv = o["background"], env.accented, CWColor.fill(ctx.resolve(bgv), look: env.look) != nil {
            let r = CGFloat(num("cornerRadius") ?? 0)
            view = AnyView(view.background(Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: r, style: .continuous)))
        } else if let r = num("cornerRadius") {
            view = AnyView(view.clipShape(RoundedRectangle(cornerRadius: CGFloat(r), style: .continuous)))
        }
        if let n = num("opacity") { view = AnyView(view.opacity(n)) }
        if let n = num("rotation") { view = AnyView(view.rotationEffect(.degrees(n))) }
        if o["accentable"]?.isTruthy == true || o["color"]?.string == "tint" {
            view = AnyView(view.widgetAccentable())
        }
        if o["privacy"]?.isTruthy == true { view = AnyView(view.privacySensitive()) }
        if type != "button", let l = str("accessibilityLabel") { view = AnyView(view.accessibilityLabel(l)) }
        return view
    }
}

/// Capsule bar: track and fill with the same height and rounding.
struct CWBar: View {
    let value: Double
    let total: Double
    let height: CGFloat
    let fill: Color
    let track: Color

    var body: some View {
        let f = total > 0 ? min(max(value / total, 0), 1) : 0
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                Capsule().fill(fill).frame(width: max(f > 0 ? height : 0, geo.size.width * f)).widgetAccentable()
            }
        }
        .frame(height: height)
    }
}

/// Ring: track and arc with the same line width, round caps, content in the middle.
struct CWRing<Content: View>: View {
    let value: Double
    let total: Double
    let lineWidth: CGFloat
    let fill: Color
    let track: Color
    var accented = false
    @ViewBuilder var content: Content

    var body: some View {
        let f = total > 0 ? min(max(value / total, 0), 1) : 0
        ZStack {
            Circle().stroke(accented ? Color.primary.opacity(0.18) : track, lineWidth: lineWidth)
            Circle().trim(from: 0, to: f)
                .stroke(fill, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .widgetAccentable()
            content
        }
        .padding(lineWidth / 2)
    }
}

/// Analog clock face for a time zone; the face dims at night.
struct CWClock: View {
    let date: Date
    let timeZone: TimeZone
    let ink: Color
    let tint: Color
    let surface: Color

    var body: some View {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.hour, .minute], from: date)
        let hour = Double(c.hour ?? 0), minute = Double(c.minute ?? 0)
        let night = hour < 6 || hour >= 19
        return Canvas { ctx, size in
            let s = min(size.width, size.height)
            let r = s / 2
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            ctx.fill(Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: s, height: s)),
                     with: .color(night ? ink.opacity(0.26) : surface))
            for i in 0..<12 {
                let a = Double(i) / 12 * 2 * .pi
                let major = i % 3 == 0
                let outer = r * 0.86, inner = r * (major ? 0.70 : 0.76)
                var p = Path()
                p.move(to: CGPoint(x: center.x + CGFloat(sin(a)) * inner, y: center.y - CGFloat(cos(a)) * inner))
                p.addLine(to: CGPoint(x: center.x + CGFloat(sin(a)) * outer, y: center.y - CGFloat(cos(a)) * outer))
                ctx.stroke(p, with: .color(ink.opacity(major ? 0.7 : 0.32)), style: StrokeStyle(lineWidth: major ? 2 : 1.2, lineCap: .round))
            }
            func hand(_ angle: Double, _ length: CGFloat, _ width: CGFloat, _ color: Color) {
                var p = Path()
                p.move(to: center)
                p.addLine(to: CGPoint(x: center.x + CGFloat(sin(angle)) * length, y: center.y - CGFloat(cos(angle)) * length))
                ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
            }
            hand((hour.truncatingRemainder(dividingBy: 12) + minute / 60) / 12 * 2 * .pi, r * 0.46, max(3, s * 0.05), ink)
            hand(minute / 60 * 2 * .pi, r * 0.7, max(2, s * 0.032), ink)
            ctx.fill(Path(ellipseIn: CGRect(x: center.x - s * 0.045, y: center.y - s * 0.045, width: s * 0.09, height: s * 0.09)),
                     with: .color(tint))
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityLabel(date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: timeZone)))
    }
}

/// `chart` node: Swift Charts, quiet axes, a gradient under lines, a marked point.
struct CWChart: View {
    let o: [String: JSONValue]
    let env: CWEnv

    struct Point: Identifiable {
        let id: Int
        let x: String
        let y: Double
    }

    var points: [Point] {
        let data = o["data"].map(env.context.resolve)?.array ?? []
        return data.enumerated().compactMap { i, v in
            if let y = v.double { return Point(id: i, x: "\(i)", y: y) }
            if let y = v["y"]?.double { return Point(id: i, x: v["x"]?.text ?? "\(i)", y: y) }
            return nil
        }
    }

    /// Index of the marked point: a number, "last", or "now" (the hour of the day for 24 points).
    func markIndex(count: Int) -> Int? {
        guard count > 0, let m = o["mark"].map(env.context.resolve) else { return nil }
        if let n = m.double { return min(max(Int(n), 0), count - 1) }
        switch m.string {
        case "last": return count - 1
        case "now":
            let h = Calendar.current.component(.hour, from: env.context.now)
            return min(Int(Double(h) / 24 * Double(count)), count - 1)
        default: return nil
        }
    }

    var body: some View {
        let look = env.look
        let color = o["color"].flatMap { CWColor.color(env.context.resolve($0), look: look) } ?? CWColor.color(.string("tint"), look: look) ?? .accentColor
        let ink2 = CWColor.color(.string("ink2"), look: look) ?? .secondary
        let kind = o["kind"]?.string ?? "bar"
        let highlight = o["highlight"].flatMap { env.context.resolve($0).double }.map(Int.init)
        let goal = o["goal"].flatMap { env.context.resolve($0).double }
        let width = CGFloat(o["lineWidth"]?.double ?? 2.5)
        let pts = points
        let mark = markIndex(count: pts.count)
        let lo = pts.map(\.y).min() ?? 0
        let hi = max(pts.map(\.y).max() ?? 1, goal ?? -Double.infinity)
        let pad = max((hi - lo) * 0.12, 0.1)
        let base = kind == "bar" ? min(0, lo) : lo - pad
        Chart {
            ForEach(pts) { p in
                switch kind {
                case "line", "area":
                    if kind == "area" {
                        AreaMark(x: .value("x", p.id), yStart: .value("base", base), yEnd: .value("y", p.y))
                            .interpolationMethod(.catmullRom)
                            .foregroundStyle(LinearGradient(colors: [color.opacity(0.5), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    }
                    LineMark(x: .value("x", p.id), y: .value("y", p.y))
                        .interpolationMethod(.catmullRom)
                        .foregroundStyle(color)
                        .lineStyle(StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
                default:
                    BarMark(x: .value("x", p.x), y: .value("y", p.y), width: .ratio(0.62))
                        .foregroundStyle(highlight == nil || highlight == p.id ? color : color.opacity(0.32))
                        .clipShape(Capsule())
                }
            }
            if let goal {
                RuleMark(y: .value("goal", goal))
                    .foregroundStyle(ink2.opacity(0.7))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            if let mark, kind != "bar", pts.indices.contains(mark) {
                let p = pts[mark]
                RuleMark(x: .value("x", p.id))
                    .foregroundStyle(ink2.opacity(0.35))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                PointMark(x: .value("x", p.id), y: .value("y", p.y))
                    .symbolSize(90)
                    .foregroundStyle(color.opacity(0.28))
                PointMark(x: .value("x", p.id), y: .value("y", p.y))
                    .symbolSize(28)
                    .foregroundStyle(color)
            }
        }
        .chartYScale(domain: base...(hi + (kind == "bar" ? 0 : pad)))
        .chartXAxis(o["axes"]?.isTruthy == true ? .automatic : .hidden)
        .chartYAxis(o["axes"]?.isTruthy == true ? .automatic : .hidden)
        .chartLegend(.hidden)
        .widgetAccentable()
    }
}

/// A whole widget at one family, with its look. The extension puts the ground in `containerBackground`;
/// the app draws it in a card of the family's size (`CustomWidgetCard`).
struct CustomWidgetBody: View {
    let widget: CustomWidget
    let family: String
    let date: Date
    var interactive = true
    var accented = false

    var body: some View {
        let look = CWLook(style: widget.style)
        let env = CWEnv(widgetId: widget.id, family: family, context: CustomWidgetContext(widget: widget, now: date),
                        look: look, actions: widget.actions, interactive: interactive, accented: accented)
        Group {
            if let root = widget.layout(for: family) {
                CWNode(node: root, env: env)
            } else {
                Text("No layout").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(CWColor.color(.string("ink"), look: look) ?? .primary)
        .tint(CWColor.color(.string("tint"), look: look) ?? .accentColor)
    }
}

/// The ground of a widget: theme gradient or `style.background`, and its texture.
struct CustomWidgetGround: View {
    let widget: CustomWidget
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let look = CWLook(style: widget.style)
        ZStack {
            look.ground(scheme)
            if let t = widget.style["texture"]?.string {
                CWTexture(kind: t, ink: CWColor.color(.string("ink"), look: look) ?? .primary)
            }
        }
    }
}

/// In-app drawing of a widget at the size iOS gives it on a 6.1 inch iPhone.
struct CustomWidgetCard: View {
    let widget: CustomWidget
    let family: String
    var date: Date = .now
    var interactive = true
    var scale: CGFloat = 1
    /// Draws it as a tinted Home Screen would: one tone on dark glass.
    var accented = false

    static func size(_ family: String) -> CGSize {
        switch family {
        case "small": CGSize(width: 170, height: 170)
        case "large": CGSize(width: 364, height: 382)
        default: CGSize(width: 364, height: 170)
        }
    }

    var body: some View {
        let s = Self.size(family)
        CustomWidgetBody(widget: widget, family: family, date: date, interactive: interactive, accented: accented)
            .padding(16)
            .frame(width: s.width, height: s.height)
            .compositingGroup()
            .modifier(CWAccentedPreview(on: accented))
            .background { if accented { Color(white: 0.16) } else { CustomWidgetGround(widget: widget) } }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.primary.opacity(0.06)))
            .scaleEffect(scale)
            .frame(width: s.width * scale, height: s.height * scale)
    }
}

/// In-app stand-in for the tinted Home Screen: accent groups full white, the rest softer.
private struct CWAccentedPreview: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        if on {
            content.grayscale(1).brightness(0.35).environment(\.colorScheme, .dark)
        } else {
            content
        }
    }
}
