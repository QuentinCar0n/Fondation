#if os(macOS)
import AppKit
import Quartz
import SwiftUI

// Quick Look on the Mac that grows out of the thumbnail a person clicked, and shrinks back into it on
// close, like in the Finder (issue #25). `.quickLookPreview` gives the panel no source, so it only faded in
// the middle of the screen. The thumbnail carries `quickLookZoomSource(id)`, the click calls
// `QuickLookZoom.shared.show(url, from: id)`. Reduce Motion: no source is given, and the panel fades.

/// A file of the panel. While it has no address yet, the panel says that it loads (#29).
/// Quick Look asks for the address on its own threads: an item of the main actor stopped the app there.
final class QuickLookItem: NSObject, QLPreviewItem, @unchecked Sendable {
    let title: String?
    /// The thumbnail it comes from.
    let source: String
    private let lock = NSLock()
    private var file: URL?

    init(url: URL?, title: String? = nil, source: String) { (file, self.title, self.source) = (url, title, source) }

    var url: URL? {
        get { lock.withLock { file } }
        set { lock.withLock { file = newValue } }
    }
    var previewItemURL: URL! { url }
    var previewItemTitle: String! { title ?? url?.lastPathComponent }
}

/// A picture of a card or of a message, before its file is on this Mac.
struct QuickLookPicture {
    let title: String
    /// Its place on screen (`quickLookZoomSource`).
    let source: String
    /// Quick Look can write on a file: both are copies.
    let here: URL?
    let fetch: @MainActor () async throws -> URL
}

/// The one owner of the preview panel for these thumbnails. It joins the responder chain of the
/// clicked window while its file is shown: that is how the panel finds its controller.
@MainActor
public final class QuickLookZoom: NSResponder {
    public static let shared = QuickLookZoom()

    private struct WeakView { weak var view: NSView? }
    private var sources: [String: WeakView] = [:]
    private var items: [QuickLookItem] = []
    private var start = 0
    private var sourceID = ""
    private weak var host: NSWindow?

    func register(_ id: String, _ view: NSView) {
        sources = sources.filter { $0.value.view != nil }
        sources[id] = WeakView(view: view)
    }

    /// Opens `url` out of the thumbnail `id`. With no such thumbnail on screen, the panel fades in.
    public func show(_ url: URL, from id: String) { show([QuickLookItem(url: url, source: id)], at: 0) }

    /// Several files: the arrow keys go from one to the next, and the panel closes into the thumbnail of
    /// the last one shown.
    func show(_ files: [QuickLookItem], at index: Int) {
        guard files.indices.contains(index), let panel = QLPreviewPanel.shared() else { return }
        (items, start) = (files, index)
        aim(at: files[index].source)
        join(sources[files[index].source]?.view?.window ?? NSApp.keyWindow)
        if panel.isVisible, panel.dataSource === self { panel.reloadData() } else { panel.makeKeyAndOrderFront(nil) }
        panel.currentPreviewItemIndex = index
    }

    /// The panel opens at once. The files that are not here come while it is open, the one asked first.
    func show(_ pictures: [QuickLookPicture], at index: Int) {
        let items = pictures.map { QuickLookItem(url: $0.here, title: $0.title, source: $0.source) }
        show(items, at: index)
        guard items.contains(where: { $0.url == nil }) else { return }
        Task {
            for n in [index] + items.indices where items[n].url == nil && holds(items[n]) {
                do {
                    items[n].url = try await pictures[n].fetch()
                    refresh(items[n])
                } catch {
                    drop(items[n], error)
                }
            }
        }
    }

    /// False once the panel closed, or shows something else.
    func holds(_ item: QuickLookItem) -> Bool { items.contains { $0 === item } }

    /// The file of an item came.
    func refresh(_ item: QuickLookItem) {
        guard let panel = QLPreviewPanel.shared(), panel.currentPreviewItem === item else { return }
        panel.refreshCurrentPreviewItem()
    }

    /// The file of an item will not come. The panel would wait for it for ever: it closes and says why, or
    /// goes on with the others when the person looks at one of them.
    private func drop(_ item: QuickLookItem, _ why: any Error) {
        guard let panel = QLPreviewPanel.shared(), let at = items.firstIndex(where: { $0 === item }) else { return }
        let seen = panel.currentPreviewItem as? QuickLookItem
        if seen === item || items.count == 1 {
            panel.close()
            MediaExport.say("Could not open image", why)
        } else {
            items.remove(at: at)
            panel.reloadData()
            panel.currentPreviewItemIndex = items.firstIndex { $0 === seen } ?? 0
        }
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
        MainActor.assumeIsolated { !items.isEmpty }
    }

    nonisolated public override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            QLPreviewPanel.shared()?.dataSource = self
            QLPreviewPanel.shared()?.delegate = self
            QLPreviewPanel.shared()?.currentPreviewItemIndex = start
        }
    }

    nonisolated public override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            items = []
            leave()
        }
    }
}

extension QuickLookZoom: @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    public func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { items.count }
    public func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        items.indices.contains(index) ? items[index] : nil
    }
    public func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        if let item = item as? QuickLookItem { aim(at: item.source) }
        return sourceFrame()
    }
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
