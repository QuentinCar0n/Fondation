import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Ring rectangle of a bot card target in an image of `size`: `target` is `[x, y, width, height]`
/// in fractions of the image (`preview_target`). `.zero` when the target is malformed.
public func previewRingRect(target: [Double], in size: CGSize) -> CGRect {
    guard target.count == 4, target.allSatisfy(\.isFinite) else { return .zero }
    return CGRect(x: target[0] * size.width, y: target[1] * size.height,
                  width: target[2] * size.width, height: target[3] * size.height)
}

/// Capture on a pending bot approval card (`preview_path`), with a 2 pt amber ring around the
/// target of the action (`preview_target`). Loaded through the timeline's store; shows nothing
/// when the daemon no longer has it (the preview is deleted once the card is answered).
public struct BotApprovalPreview: View {
    @Environment(\.timelineStore) private var store
    let path: String
    let target: [Double]?
    var maxHeight: CGFloat
    @State private var image: Image?
    @State private var aspect: CGFloat = 16.0 / 10.0
    @State private var failed = false

    public init(path: String, target: [Double]?, maxHeight: CGFloat = 220) {
        self.path = path
        self.target = target
        self.maxHeight = maxHeight
    }

    public var body: some View {
        Group {
            if let image {
                image
                    .resizable()
                    .aspectRatio(aspect, contentMode: .fit)
                    .overlay {
                        if let target {
                            GeometryReader { geo in
                                let r = previewRingRect(target: target, in: geo.size)
                                RoundedRectangle(cornerRadius: 3)
                                    .stroke(FondationPalette.amber, lineWidth: 2)
                                    .frame(width: max(r.width, 4), height: max(r.height, 4))
                                    .position(x: r.midX, y: r.midY)
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.12), lineWidth: 1))
                    .frame(maxHeight: maxHeight, alignment: .leading)
                    .accessibilityElement()
                    .accessibilityLabel("Screen preview of the action")
            } else if !failed {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.primary.opacity(0.06))
                    .aspectRatio(aspect, contentMode: .fit)
                    .frame(maxHeight: maxHeight * 0.6, alignment: .leading)
                    .overlay { ProgressView().controlSize(.small) }
                    .accessibilityLabel("Loading screen preview")
            }
        }
        .task(id: path) { await load() }
    }

    private func load() async {
        guard let store else { failed = true; return }
        var req = URLRequest(url: store.botPreviewURL(path))
        req.timeoutInterval = 15
        guard let (data, resp) = try? await store.session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let decoded = Self.decode(data) else {
            if !Task.isCancelled { failed = true }
            return
        }
        aspect = decoded.aspect
        image = decoded.image
    }

    static func decode(_ data: Data) -> (image: Image, aspect: CGFloat)? {
        #if canImport(UIKit)
        guard let ui = UIImage(data: data), ui.size.width > 0, ui.size.height > 0 else { return nil }
        return (Image(uiImage: ui), ui.size.width / ui.size.height)
        #elseif canImport(AppKit)
        guard let ns = NSImage(data: data), ns.size.width > 0, ns.size.height > 0 else { return nil }
        return (Image(nsImage: ns), ns.size.width / ns.size.height)
        #else
        return nil
        #endif
    }
}
