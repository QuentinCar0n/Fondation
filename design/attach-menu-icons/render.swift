import SwiftUI
import AppKit

func hex(_ v: UInt32, _ a: Double = 1) -> Color {
    Color(.sRGB, red: Double((v >> 16) & 0xFF)/255, green: Double((v >> 8) & 0xFF)/255, blue: Double(v & 0xFF)/255, opacity: a)
}
enum FStyle {
    static func fg(_ s: ColorScheme) -> Color { s == .dark ? hex(0xF5F5F5) : hex(0x0A0A0A) }
    static func fgMuted(_ s: ColorScheme) -> Color { s == .dark ? hex(0xA1A1A1) : hex(0x737373) }
    static func border(_ s: ColorScheme) -> Color { s == .dark ? hex(0x303030) : hex(0xE3E3E3) }
    static func hairline(_ s: ColorScheme) -> Color { s == .dark ? hex(0x2A2A2A) : hex(0x000000, 0.1) }
    static let surfaceDark = hex(0x0C0C0C)
}
struct Chrome: ViewModifier {
    let scheme: ColorScheme
    func body(content: Content) -> some View {
        content
            .background(scheme == .dark ? FStyle.surfaceDark : hex(0xFFFFFF))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(FStyle.hairline(scheme), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 14, y: 14)
    }
}

// BEFORE: current code
struct OldRow: View {
    let scheme: ColorScheme; let icon: String; let title: String; let detail: String; var hover = false
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.fg(scheme))
                .frame(width: 28, height: 28)
                .background(FStyle.fg(scheme).opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(FStyle.border(scheme), lineWidth: 0.5))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.fg(scheme))
                Text(detail).font(.system(size: 11)).foregroundStyle(FStyle.fgMuted(scheme)).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6).padding(.vertical, 5)
        .background(hover ? FStyle.fg(scheme).opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
struct OldPanel: View {
    let scheme: ColorScheme
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Add to message").font(.system(size: 11, weight: .semibold)).foregroundStyle(FStyle.fgMuted(scheme))
                .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 4)
            OldRow(scheme: scheme, icon: "doc", title: "Files…", detail: "Documents, code, PDFs")
            OldRow(scheme: scheme, icon: "photo.on.rectangle", title: "Photos…", detail: "Images and videos", hover: true)
            OldRow(scheme: scheme, icon: "folder", title: "Folder…", detail: "Reference a folder on this Mac")
            Rectangle().fill(FStyle.border(scheme)).frame(height: 1).padding(.vertical, 4).padding(.horizontal, 6)
            OldRow(scheme: scheme, icon: "square.grid.2x2", title: "Connectors", detail: "Apps and MCP servers")
            OldRow(scheme: scheme, icon: "book.pages", title: "Skills", detail: "Reusable instructions")
        }
        .padding(4).frame(width: 248).modifier(Chrome(scheme: scheme))
    }
}

// AFTER
struct Item { let icon: String; let title: String; let tint: Color }
let items: [Item] = [
    .init(icon: "doc.text", title: "Files…", tint: .blue),
    .init(icon: "photo.on.rectangle.angled", title: "Photos…", tint: .pink),
    .init(icon: "folder", title: "Folder…", tint: .cyan),
    .init(icon: "link", title: "Connectors", tint: .purple),
    .init(icon: "wand.and.stars", title: "Skills", tint: .orange),
]
struct NewRow: View {
    let scheme: ColorScheme; let item: Item; let tinted: Bool; var style = 0; var hover = false
    var tile: CGFloat; var sym: CGFloat; var rowH: CGFloat
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: tile >= 24 ? 7 : 6, style: .continuous)
        if style >= 2 { refined(shape) } else { HStack(spacing: 9) {
            Image(systemName: item.icon)
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: sym, weight: .medium))
                .foregroundStyle(tinted ? item.tint : FStyle.fg(scheme).opacity(scheme == .dark ? 0.9 : 0.8))
                .frame(width: tile, height: tile)
                .background(tinted ? item.tint.opacity(scheme == .dark ? 0.18 : 0.12) : FStyle.fg(scheme).opacity(scheme == .dark ? 0.08 : 0.05), in: shape)
                .overlay(shape.strokeBorder(tinted ? item.tint.opacity(scheme == .dark ? 0.22 : 0.14) : FStyle.fg(scheme).opacity(scheme == .dark ? 0.08 : 0.06), lineWidth: 1))
            Text(item.title).font(.system(size: 13)).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 5)
        .frame(height: rowH)
        .background(hover ? FStyle.fg(scheme).opacity(scheme == .dark ? 0.08 : 0.06) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
    }
    func refined(_ shape: RoundedRectangle) -> some View {
        let dark = scheme == .dark
        return HStack(spacing: 9) {
            Image(systemName: item.icon)
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: sym, weight: .medium))
                .foregroundStyle(style == 3 ? item.tint : FStyle.fg(scheme).opacity(dark ? 0.92 : 0.78))
                .frame(width: tile, height: tile)
                .background(FStyle.fg(scheme).opacity(hover ? (dark ? 0.10 : 0.07) : (dark ? 0.07 : 0.045)), in: shape)
                .overlay(shape.strokeBorder(dark ? Color.white.opacity(0.08) : Color.black.opacity(0.04), lineWidth: 1))
            Text(item.title).font(.system(size: 13)).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 5)
        .frame(height: rowH)
        .background(hover ? FStyle.fg(scheme).opacity(dark ? 0.07 : 0.05) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}
struct NewPanel: View {
    let scheme: ColorScheme; let tinted: Bool; var style = 0
    var tile: CGFloat = 22; var sym: CGFloat = 12; var rowH: CGFloat = 30; var width: CGFloat = 196
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Add to message").font(.system(size: 11, weight: .semibold)).foregroundStyle(FStyle.fgMuted(scheme))
                .padding(.horizontal, 9).padding(.top, 5).padding(.bottom, 3)
            ForEach(0..<3) { i in NewRow(scheme: scheme, item: items[i], tinted: tinted, style: style, hover: i == 1, tile: tile, sym: sym, rowH: rowH) }
            Rectangle().fill(FStyle.border(scheme)).frame(height: 1).padding(.vertical, 4).padding(.horizontal, 6)
            ForEach(3..<5) { i in NewRow(scheme: scheme, item: items[i], tinted: tinted, style: style, tile: tile, sym: sym, rowH: rowH) }
        }
        .padding(4).frame(width: width).modifier(Chrome(scheme: scheme))
    }
}

struct Board: View {
    let scheme: ColorScheme; let title: String; let panels: [(String, AnyView)]
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(FStyle.fgMuted(scheme))
            HStack(alignment: .top, spacing: 36) {
                ForEach(Array(panels.enumerated()), id: \.offset) { _, p in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(p.0).font(.system(size: 11, weight: .medium)).foregroundStyle(FStyle.fgMuted(scheme))
                        p.1
                    }
                }
            }
        }
        .padding(.horizontal, 32).padding(.top, 24).padding(.bottom, 48)
        .background(scheme == .dark ? hex(0x161616) : hex(0xF4F4F4))
        .environment(\.colorScheme, scheme)
    }
}

@MainActor func save(_ v: some View, _ path: String) {
    let r = ImageRenderer(content: v); r.scale = 2
    guard let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { print("fail", path); return }
    try! png.write(to: URL(fileURLWithPath: path)); print("wrote", path)
}

let out = CommandLine.arguments[1]
let iter = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "1"
MainActor.assumeIsolated {
    for s in [ColorScheme.light, .dark] {
        let name = s == .dark ? "dark" : "light"
        if iter == "1" {
            save(Board(scheme: s, title: "Iteration 1 (\(name))", panels: [
                ("Before", AnyView(OldPanel(scheme: s))),
                ("A: neutral, hierarchical", AnyView(NewPanel(scheme: s, tinted: false))),
                ("B: tinted per type", AnyView(NewPanel(scheme: s, tinted: true))),
            ]), "\(out)/iter1-\(name).png")
        }
        if iter == "final" {
            save(Board(scheme: s, title: "Add to message (\(name))", panels: [
                ("Before", AnyView(OldPanel(scheme: s))),
                ("After (shipped)", AnyView(NewPanel(scheme: s, tinted: false, style: 2, width: 200))),
            ]), "\(out)/final-\(name).png")
        }
        if iter == "2" {
            save(Board(scheme: s, title: "Iteration 2 (\(name))", panels: [
                ("Before", AnyView(OldPanel(scheme: s))),
                ("A2: neutral, refined", AnyView(NewPanel(scheme: s, tinted: false, style: 2, width: 200))),
                ("C: neutral tile, tinted glyph", AnyView(NewPanel(scheme: s, tinted: false, style: 3, width: 200))),
            ]), "\(out)/iter2-\(name).png")
        }
    }
}
