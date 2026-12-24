#if os(macOS)
import AppKit
import Quartz
import SwiftUI

// Quick Look on the Mac that grows out of the thumbnail a person clicked, and shrinks back into it on
// close, like in the Finder (issue #25). `.quickLookPreview` gives the panel no source, so it only faded in
// the middle of the screen. The thumbnail carries `quickLookZoomSource(id)`, the click calls
// `QuickLookZoom.shared.show(url, from: id)`. Reduce Motion: no source is given, and the panel fades.

/// The one owner of the preview panel for these thumbnails. It joins the responder chain of the
/// clicked window while its file is shown: that is how the panel finds its controller.
@MainActor
public final class QuickLookZoom: NSResponder {
    public static let shared = QuickLookZoom()

    private struct WeakView { weak var view: NSView? }
    private var sources: [String: WeakView] = [:]
    private var item: URL?
    private var sourceID = ""
    private weak var host: NSWindow?

    func register(_ id: String, _ view: NSView) {
        sources = sources.filter { $0.value.view != nil }
        sources[id] = WeakView(view: view)
    }

    /// Opens `url` out of the thumbnail `id`. With no such thumbnail on screen, the panel fades in.
    public func show(_ url: URL, from id: String) {
        guard let panel = QLPreviewPanel.shared() else { return }
        item = url
        aim(at: id)
        join(sources[id]?.view?.window ?? NSApp.keyWindow)
        if panel.isVisible, panel.dataSource === self { panel.reloadData() } else { panel.makeKeyAndOrderFront(nil) }
    }

    func aim(at id: String) { sourceID = id }

    /// Where the panel comes from and goes back to, on screen. Empty: it fades instead.
    func sourceFrame(reduceMotion: Bool = FMotion.reduced) -> NSRect {
        guard !reduceMotion, let v = sources[sourceID]?.view, let w = v.window, !v.visibleRect.isEmpty else { return .zero }
        return w.convertToScreen(v.convert(v.bounds, to: nil))
    }

    // MARK: Responder chain

    private func join(_ window: NSWindow?) {
        guard let window, host !== window else { return }
        leave()
        nextResponder = window.nextResponder
        window.nextResponder = self
        host = window
    }

    private func leave() {
        if let host, host.nextResponder === self { host.nextResponder = nextResponder }
        nextResponder = nil
        host = nil
    }

    nonisolated public override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { item != nil }
    }

    nonisolated public override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            QLPreviewPanel.shared()?.dataSource = self
            QLPreviewPanel.shared()?.delegate = self
        }
    }

    nonisolated public override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            item = nil
            leave()
        }
    }
}

extension QuickLookZoom: @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    public func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { item == nil ? 0 : 1 }
    public func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! { item as NSURL? }
    public func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect { sourceFrame() }
}

private struct QuickLookZoomAnchor: NSViewRepresentable {
    let id: String
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        QuickLookZoom.shared.register(id, v)
        return v
    }
    func updateNSView(_ view: NSView, context: Context) { QuickLookZoom.shared.register(id, view) }
}

public extension View {
    /// Thumbnail a Quick Look opened with `QuickLookZoom` grows out of.
    func quickLookZoomSource(_ id: String) -> some View {
        background { QuickLookZoomAnchor(id: id).accessibilityHidden(true) }
    }
}
#endif
