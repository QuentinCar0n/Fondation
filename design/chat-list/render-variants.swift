// Renders the two chat list variants as static PNG mockups (iPhone 393 x 852 pt, @3x).
// Run: swift design/chat-list/render-variants.swift design/chat-list
// Liquid Glass is not drawn by ImageRenderer: glass surfaces use a flat translucent fill here.
import SwiftUI
import AppKit

let screen = Color(red: 0x0A / 255, green: 0x0A / 255, blue: 0x0A / 255)
let fg = Color(white: 0.96)
let muted = Color(white: 0.52)
let border = Color(white: 0.10)
let chipBg = Color(white: 0.12)
let sky = Color(red: 0, green: 0.74, blue: 1)
let amber = Color(red: 1, green: 0.73, blue: 0)
let red = Color(red: 1, green: 0.39, blue: 0.40)
let claude = Color(red: 0.85, green: 0.47, blue: 0.34)

enum St { case none, working, approval, failed, done }
struct Chat { let title: String; let time: String; let st: St; var pr: Int? = nil; var project: String? = nil }

struct Glyph: View {
    let st: St
    var body: some View {
        switch st {
        case .none: Color.clear.frame(width: 10, height: 10)
        case .working: Circle().trim(from: 0, to: 0.72).stroke(sky, style: .init(lineWidth: 1.6, lineCap: .round)).frame(width: 10, height: 10)
        case .approval: Circle().fill(amber).frame(width: 8, height: 8).frame(width: 10, height: 10)
        case .failed: Circle().fill(red).frame(width: 8, height: 8).frame(width: 10, height: 10)
        case .done: Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(muted).frame(width: 10, height: 10)
        }
    }
}

struct ProviderMark: View {
    var body: some View {
        Image(systemName: "asterisk").font(.system(size: 11, weight: .bold)).foregroundStyle(claude.opacity(0.8))
    }
}

struct ProjectIcon: View {
    let name: String; let color: Color; var size: CGFloat = 24
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous).fill(color.opacity(0.22))
            .overlay(Text(String(name.prefix(1))).font(.system(size: size * 0.5, weight: .semibold)).foregroundStyle(color))
            .frame(width: size, height: size)
    }
}

struct Row: View {
    let c: Chat; var indent: CGFloat = 20
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Glyph(st: c.st).frame(width: 12)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(c.title).font(.system(size: 16, weight: c.st == .done ? .semibold : .regular)).foregroundStyle(fg).lineLimit(1)
                    Spacer(minLength: 4)
                    ProviderMark()
                }
                HStack(spacing: 4) {
                    switch c.st {
                    case .working: Text("Working 3m").foregroundStyle(sky)
                    case .approval: Text("Needs approval").foregroundStyle(amber)
                    case .failed: Text("Failed").foregroundStyle(red)
                    default: EmptyView()
                    }
                    if c.st == .working || c.st == .approval || c.st == .failed { Text("·").foregroundStyle(muted) }
                    Text(c.time).foregroundStyle(muted)
                    if let p = c.project { Text("·").foregroundStyle(muted); Text(p).foregroundStyle(muted) }
                    Spacer(minLength: 0)
                    if let pr = c.pr {
                        Image(systemName: "arrow.triangle.pull").font(.system(size: 10))
                        Text("\(pr)").monospacedDigit()
                    }
                }
                .font(.system(size: 13)).foregroundStyle(Color(red: 0.37, green: 0.91, blue: 0.71))
            }
        }
        .padding(.leading, indent).padding(.trailing, 20).frame(height: 54)
    }
}

struct SectionHeader: View {
    let title: String; var count: Int? = nil; var trailing: String? = nil
    var body: some View {
        HStack {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(muted)
            if let count { Text("\(count)").font(.system(size: 13)).foregroundStyle(muted.opacity(0.7)) }
            Spacer()
            if let trailing { Image(systemName: trailing).font(.system(size: 14)).foregroundStyle(muted) }
        }
        .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 4)
    }
}

struct ProjectRow: View {
    let name: String; let color: Color; let count: Int; let time: String; let expanded: Bool; var dot: Color? = nil
    var body: some View {
        HStack(spacing: 12) {
            ProjectIcon(name: name, color: color)
            Text(name).font(.system(size: 16, weight: .medium)).foregroundStyle(fg).lineLimit(1)
            Text("\(count)").font(.system(size: 13)).foregroundStyle(muted)
            if let dot { Circle().fill(dot).frame(width: 6, height: 6) }
            Spacer()
            Text(time).font(.system(size: 13)).foregroundStyle(muted)
            Image(systemName: "plus").font(.system(size: 14)).foregroundStyle(muted).frame(width: 28)
            Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(muted.opacity(0.6))
                .rotationEffect(.degrees(expanded ? 90 : 0))
        }
        .padding(.horizontal, 20).frame(height: 48)
    }
}

struct ShowAll: View {
    let n: Int; var indent: CGFloat = 42
    var body: some View {
        Text("Show all \(n)").font(.system(size: 14)).foregroundStyle(muted)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, indent).frame(height: 34)
    }
}

struct Header: View {
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                (Text("Fondation ").foregroundStyle(fg) + Text("Ultra").foregroundStyle(claude)).font(.system(size: 20, weight: .semibold))
                Spacer()
                Image(systemName: "magnifyingglass").font(.system(size: 17)).foregroundStyle(fg).frame(width: 40, height: 40)
                    .background(Circle().fill(Color.white.opacity(0.08)))
                Circle().fill(Color(white: 0.25)).frame(width: 32, height: 32).overlay(Text("Q").font(.system(size: 14, weight: .semibold)).foregroundStyle(fg))
            }
            .padding(.horizontal, 20).padding(.top, 58).padding(.bottom, 8)
        }
    }
}

func chip(_ t: String, icon: String? = nil, chevron: Bool = false) -> some View {
    HStack(spacing: 6) {
        if let icon { Image(systemName: icon).font(.system(size: 13)) }
        Text(t).font(.system(size: 14))
        if chevron { Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)) }
    }
    .foregroundStyle(muted).padding(.horizontal, 11).frame(height: 30)
    .background(Capsule().fill(chipBg)).overlay(Capsule().stroke(Color(white: 0.16)))
}

struct Dock: View {
    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 40) {
                ForEach(["bubble.left.and.bubble.right.fill", "arrow.triangle.pull", "chart.bar"], id: \.self) { s in
                    Image(systemName: s).font(.system(size: 19)).foregroundStyle(s.hasPrefix("bubble") ? claude : muted)
                }
            }
            .padding(.horizontal, 28).frame(height: 56).background(Capsule().fill(Color(white: 0.16).opacity(0.92)))
            Spacer()
            Image(systemName: "square.and.pencil").font(.system(size: 20, weight: .medium)).foregroundStyle(.white)
                .frame(width: 56, height: 56).background(Circle().fill(claude))
        }
        .padding(.horizontal, 20).padding(.bottom, 30)
    }
}

// Variant A: one scroll, Pinned / Chats / Projects (inline previews).
struct VariantA: View {
    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                Header()
                HStack(spacing: 8) { chip("All environments", chevron: true); chip("All projects", chevron: true); chip("Select", icon: "checkmark.circle") }
                    .padding(.horizontal, 20).padding(.bottom, 4)
                SectionHeader(title: "Pinned")
                Row(c: Chat(title: "Fondation release checklist", time: "1h", st: .none, project: "Fondation"))
                SectionHeader(title: "Chats", trailing: "chevron.down")
                Row(c: Chat(title: "Weekend trip ideas for Big Sur", time: "now", st: .working))
                Row(c: Chat(title: "Explain Rust lifetimes with examples", time: "2h", st: .done))
                Row(c: Chat(title: "Draft email to the landlord", time: "yesterday", st: .none))
                ShowAll(n: 9, indent: 42)
                SectionHeader(title: "Projects", count: 5)
                ProjectRow(name: "Soma_News", color: .orange, count: 7, time: "5m", expanded: true, dot: amber)
                Row(c: Chat(title: "Fix RSS dedupe on cold start", time: "5m", st: .approval), indent: 30)
                Row(c: Chat(title: "Newsletter layout v2", time: "3h", st: .none, pr: 128), indent: 30)
                ShowAll(n: 7, indent: 52)
                ProjectRow(name: "Jumpspace", color: .cyan, count: 3, time: "1h", expanded: false, dot: sky)
                ProjectRow(name: "Augura", color: .purple, count: 12, time: "1d", expanded: false)
                ProjectRow(name: "Karla", color: .pink, count: 2, time: "3d", expanded: false, dot: red)
                Spacer(minLength: 0)
            }
            Dock()
        }
        .frame(width: 393, height: 852).background(screen)
    }
}

// Variant B: segmented Chats | Projects, project cards open a project screen.
struct VariantB: View {
    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                Header()
                HStack(spacing: 0) {
                    Text("Chats").font(.system(size: 14, weight: .semibold)).foregroundStyle(fg)
                        .frame(maxWidth: .infinity).frame(height: 32).background(Capsule().fill(Color(white: 0.2)))
                    Text("Projects").font(.system(size: 14, weight: .medium)).foregroundStyle(muted).frame(maxWidth: .infinity).frame(height: 32)
                }
                .padding(3).background(Capsule().fill(chipBg)).padding(.horizontal, 20).padding(.bottom, 8)
                SectionHeader(title: "Today")
                Row(c: Chat(title: "Weekend trip ideas for Big Sur", time: "now", st: .working))
                Row(c: Chat(title: "Fix RSS dedupe on cold start", time: "5m", st: .approval, project: "Soma_News"))
                Row(c: Chat(title: "Explain Rust lifetimes with examples", time: "2h", st: .done))
                Row(c: Chat(title: "Newsletter layout v2", time: "3h", st: .none, pr: 128, project: "Soma_News"))
                SectionHeader(title: "Yesterday")
                Row(c: Chat(title: "Draft email to the landlord", time: "1d", st: .none))
                Row(c: Chat(title: "Onboarding flow copy", time: "1d", st: .failed, project: "Karla"))
                SectionHeader(title: "Projects (other tab)")
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        card("Soma_News", .orange, "7 chats · 5m")
                        card("Jumpspace", .cyan, "3 chats · 1h")
                    }
                }.padding(.horizontal, 20)
                Spacer(minLength: 0)
            }
            Dock()
        }
        .frame(width: 393, height: 852).background(screen)
    }

    func card(_ n: String, _ c: Color, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ProjectIcon(name: n, color: c, size: 28)
            Text(n).font(.system(size: 15, weight: .medium)).foregroundStyle(fg)
            Text(sub).font(.system(size: 12)).foregroundStyle(muted)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(white: 0.09)))
    }
}

@MainActor func render<V: View>(_ v: V, to path: String) {
    let r = ImageRenderer(content: v.environment(\.colorScheme, .dark))
    r.scale = 3
    guard let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { print("render failed: \(path)"); return }
    try! png.write(to: URL(fileURLWithPath: path))
    print("wrote \(path)")
}

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
MainActor.assumeIsolated {
    render(VariantA(), to: "\(out)/variant-a-sections.png")
    render(VariantB(), to: "\(out)/variant-b-segmented.png")
}
