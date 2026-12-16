// Renders the bottom of the Mac sidebar before and after the "Back" row removal.
// Run: swift -module-cache-path $TMPDIR/mc design/sidebar-back/render-footer.swift design/sidebar-back
// Mirrors FondationMacApp.swift: Settled shelf header (33 pt), footer row (40 pt, 32 pt icon buttons),
// account bar placeholder. Before: a page (Pull requests) is open, so the footer shows "Back".
// After: the footer keeps its shortcuts and the open page's icon is highlighted.
import SwiftUI
import AppKit

let bg = Color(red: 0x16 / 255, green: 0x16 / 255, blue: 0x16 / 255)
let text = Color(white: 0.85)
let muted = Color(red: 0x8B / 255, green: 0x8B / 255, blue: 0x8B / 255)
let strong = Color.white

struct IconButton: View {
    let symbol: String
    var active = false
    var body: some View {
        Image(systemName: symbol).font(.system(size: 15))
            .foregroundStyle(active ? strong : muted)
            .frame(width: 32, height: 32)
            .background(active ? Color.white.opacity(0.06) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct Footer: View {
    let after: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(after ? "After: Pull requests open" : "Before: Pull requests open")
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(muted)
                .padding(.horizontal, 18).padding(.vertical, 10)
            HStack {
                Text("Settled").font(.system(size: 13))
                Spacer()
                Text("0").font(.system(size: 13))
                Image(systemName: "chevron.right").font(.system(size: 9.5, weight: .semibold))
            }
            .foregroundStyle(text).padding(.horizontal, 18).frame(height: 33)
            if after {
                HStack(spacing: 4) {
                    IconButton(symbol: "gearshape")
                    IconButton(symbol: "arrow.triangle.pull", active: true)
                    IconButton(symbol: "smallcircle.filled.circle")
                    IconButton(symbol: "chart.bar")
                    Spacer()
                }
                .padding(.horizontal, 10).frame(height: 40)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.left").font(.system(size: 12))
                    Text("Back").font(.system(size: 13))
                    Spacer()
                }
                .foregroundStyle(text).padding(.horizontal, 18).frame(height: 40)
            }
            HStack(spacing: 10) {
                Circle().fill(Color.gray.opacity(0.5)).frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Account").font(.system(size: 13, weight: .semibold)).foregroundStyle(strong)
                    Text("account bar (unchanged)").font(.system(size: 11)).foregroundStyle(muted)
                }
                Spacer()
            }
            .padding(.horizontal, 14).frame(height: 52)
        }
        .frame(width: 260)
        .background(bg)
    }
}

@MainActor func render(_ after: Bool, to dir: URL) {
    let r = ImageRenderer(content: Footer(after: after).environment(\.colorScheme, .dark))
    r.scale = 2
    guard let img = r.nsImage, let tiff = img.tiffRepresentation,
          let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
    try? png.write(to: dir.appendingPathComponent(after ? "after-footer.png" : "before-footer.png"))
}

let dir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
MainActor.assumeIsolated {
    render(false, to: dir)
    render(true, to: dir)
}
