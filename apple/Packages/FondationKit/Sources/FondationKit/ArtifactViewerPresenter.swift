import SwiftUI
import WebKit

// Opens the viewer of an artifact: over the app on iPhone and iPad, where it grows out of the card's
// picture and goes back into it, and in a window of its own on the Mac.

@MainActor
enum ArtifactViewerPresenter {
    #if os(iOS)
    static func open(_ item: TurnItem, store: FondationStoreViewModel, picture: CGImage? = nil, card: ArtifactPictureRequest? = nil) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        // iPad with two windows: the window that holds the card.
        let source = ArtifactZoomSources.shared.view(item.id)
        guard let window = source?.window ?? scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow,
              var top = window.rootViewController else { return }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        guard !(top is ArtifactViewerController) else { return }
        top.present(ArtifactViewerController(ArtifactViewerModel(item, store: store, opening: picture, cardPicture: card), itemId: item.id), animated: true)
    }
    #else
    private static var windows: [String: (window: NSWindow, closed: any NSObjectProtocol)] = [:]

    static func open(_ item: TurnItem, store: FondationStoreViewModel, picture: CGImage? = nil, card: ArtifactPictureRequest? = nil) {
        if let open = windows[item.id] {
            open.window.makeKeyAndOrderFront(nil)
            return
        }
        let model = ArtifactViewerModel(item, store: store, opening: picture, cardPicture: card)
        let hosting = NSHostingController(rootView: ArtifactWindowRoot(model: model))
        hosting.sceneBridgingOptions = [.toolbars, .title]
        let w = NSWindow(contentViewController: hosting)
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.toolbarStyle = .unified
        w.title = model.title
        w.isReleasedWhenClosed = false
        w.tabbingMode = .disallowed
        w.contentMinSize = NSSize(width: 360, height: 420)
        w.setContentSize(NSSize(width: 760, height: 820))
        if let front = NSApp.keyWindow { w.setFrameOrigin(NSPoint(x: front.frame.midX - 380, y: max(front.frame.midY - 410, 40))) } else { w.center() }
        let id = item.id
        let closed = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { _ in
            MainActor.assumeIsolated {
                if let gone = windows.removeValue(forKey: id) { NotificationCenter.default.removeObserver(gone.closed) }
            }
        }
        windows[id] = (w, closed)
        w.makeKeyAndOrderFront(nil)
    }
    #endif
}

/// A swipe down closes the viewer from its bar, or from the page when the page is at its top and does
/// not use the drag itself.
enum ArtifactSwipe {
    static func mayClose(start: CGPoint, velocity: CGVector, bar: CGFloat, pageAtTop: Bool, pageDrags: Bool) -> Bool {
        guard velocity.dy > 0, velocity.dy > 1.5 * abs(velocity.dx) else { return false }
        return start.y <= bar || (pageAtTop && !pageDrags)
    }

    /// A quick flick is over before the system's own drag starts: it closes when the finger leaves.
    static func flickCloses(moved: CGSize, velocity: CGSize) -> Bool {
        moved.height > 60 && moved.height > 1.5 * abs(moved.width) && velocity.height > 500
    }
}

#if os(iOS)
final class ArtifactViewerController: UIHostingController<AnyView> {
    private weak var page: ArtifactPageHost?
    /// The page has a surface that follows the finger by itself (canvas, slider, map): only the bar
    /// at the top closes then.
    private var pageDrags = false
    private var pullFromTop = false

    init(_ model: ArtifactViewerModel, itemId: String) {
        super.init(rootView: AnyView(EmptyView()))
        rootView = AnyView(ArtifactViewer(model: model, onClose: { [weak self] in self?.close() },
                                          onHost: { [weak self] in self?.watch($0) })
            .environment(\.timelineStore, model.store))
        modalPresentationStyle = .fullScreen
        followColorScheme()
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.followColorScheme() }
        }
        if FMotion.reduced {
            modalTransitionStyle = .crossDissolve
        } else {
            let options = UIViewController.Transition.ZoomOptions()
            options.interactiveDismissShouldBegin = { [weak self] context in self?.mayClose(context) ?? true }
            preferredTransition = .zoom(options: options) { _ in ArtifactZoomSources.shared.view(itemId) }
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// Settings > Appearance > Color scheme: the app's own screens get it from SwiftUI, this one does not.
    private func followColorScheme() {
        let raw = UserDefaults.standard.string(forKey: MobilePref.colorScheme.key) ?? MobilePref.defaultColorScheme
        let style: UIUserInterfaceStyle = switch MobilePref.colorScheme(raw) {
        case .light?: .light
        case .dark?: .dark
        default: .unspecified
        }
        if overrideUserInterfaceStyle != style { overrideUserInterfaceStyle = style }
    }

    /// The question before a link and the share sheet look like the screen under them.
    override func present(_ next: UIViewController, animated: Bool, completion: (() -> Void)? = nil) {
        next.overrideUserInterfaceStyle = overrideUserInterfaceStyle
        super.present(next, animated: animated, completion: completion)
    }

    private func watch(_ host: ArtifactPageHost) {
        page?.webView?.scrollView.panGestureRecognizer.removeTarget(self, action: #selector(pulled))
        page = host
        pageDrags = false
        host.webView.scrollView.panGestureRecognizer.addTarget(self, action: #selector(pulled))
        Task { [weak self, weak host] in
            for _ in 0..<50 where host?.loaded == false { try? await Task.sleep(for: .milliseconds(100)) }
            let found = try? await host?.webView.evaluateJavaScript("""
                [...document.querySelectorAll('canvas,input[type=range],[draggable=true],body *')].slice(0,3000).some(e=>
                e.matches('canvas,input[type=range],[draggable=true]')||['none','pan-x','pinch-zoom'].includes(getComputedStyle(e).touchAction))
                """)
            self?.pageDrags = (found as? Bool) ?? false
        }
    }

    /// Everything `ArtifactSwipe` refuses stays with the page: scroll, zoom, a finger along a chart.
    private func mayClose(_ context: UIViewController.Transition.ZoomOptions.InteractionContext) -> Bool {
        let bar = view.safeAreaInsets.top + 56
        return ArtifactSwipe.mayClose(start: context.location, velocity: context.velocity, bar: bar, pageAtTop: pageAtTop, pageDrags: pageDrags)
    }

    @objc private func pulled(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began: pullFromTop = pageAtTop && !pageDrags && pan.numberOfTouches == 1
        case .ended where pullFromTop:
            let t = pan.translation(in: view), v = pan.velocity(in: view)
            if ArtifactSwipe.flickCloses(moved: CGSize(width: t.x, height: t.y), velocity: CGSize(width: v.x, height: v.y)) { close() }
        default: break
        }
    }

    private func close() {
        if !isBeingDismissed { dismiss(animated: true) }
    }

    private var pageAtTop: Bool {
        guard let s = page?.webView?.scrollView else { return true }
        return s.contentOffset.y <= -s.adjustedContentInset.top + 1 && s.zoomScale <= s.minimumZoomScale + 0.01
    }
}
#else
/// The fonts and the color scheme of Settings > Appearance, as in the main window.
private struct ArtifactWindowRoot: View {
    let model: ArtifactViewerModel
    @State private var fonts = AppFonts.load()

    private var scheme: ColorScheme? {
        switch model.store.settings?.theme {
        case "dark": .dark
        case "light": .light
        default: nil
        }
    }

    var body: some View {
        ArtifactViewer(model: model)
            .preferredColorScheme(scheme)
            .environment(\.timelineStore, model.store)
            .appTextSize(fonts)
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)) { _ in
                let now = AppFonts.load()
                if now != fonts { fonts = now }
            }
    }
}
#endif
