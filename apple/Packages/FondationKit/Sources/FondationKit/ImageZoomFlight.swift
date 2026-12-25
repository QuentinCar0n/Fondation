import SwiftUI

#if os(iOS)
import UIKit

// A picture goes from its thumbnail to full screen, and back, as one image view (#25). The zoom of the system blends the page
// into the thumbnail: for a moment two pictures lie over each other. Here the page comes without an animation, invisible. One
// image view flies from the exact rect, crop and corners of the thumbnail to the picture of the page. The thumbnail and the
// picture of the page are hidden from the first frame to the last; the page, black with its buttons, only fades.

/// The two ends of the flight. Marks in the views say where they are.
@MainActor
enum ImageZoom {
    struct Place: Hashable {
        let space: AnyHashable
        let id: AnyHashable
    }

    /// One end of the flight, in the window: the rect, the part of the window that the scroll views leave to it, the corners.
    struct End: Equatable {
        var rect: CGRect
        var clip: CGRect
        var radius: CGFloat = 0
        var corners: CACornerMask = .all

        /// Less than a point away: nobody sees it.
        func isNear(_ other: End) -> Bool {
            abs(rect.minX - other.rect.minX) < 1 && abs(rect.minY - other.rect.minY) < 1 && abs(rect.width - other.rect.width) < 1 && abs(rect.height - other.rect.height) < 1
        }
    }

    private struct Source { weak var mark: ImageZoomMark? }
    private static var sources: [Place: [Source]] = [:]

    static func show(_ mark: ImageZoomMark, at place: Place) {
        sources = sources.mapValues { $0.filter { $0.mark != nil && $0.mark !== mark } }.filter { !$0.value.isEmpty }
        sources[place, default: []].append(Source(mark: mark))
    }

    /// SwiftUI may draw a thumbnail twice for a moment: the newest one that shows.
    static func thumbnail(_ place: Place) -> ImageZoomMark? {
        let marks = (sources[place] ?? []).compactMap(\.mark).filter { $0.place == place && $0.window != nil }
        return marks.last { $0.landing != nil } ?? marks.last
    }

    /// The largest rect of `ratio` (width over height) in `box`, in the middle.
    nonisolated static func fitted(_ ratio: CGFloat, in box: CGRect) -> CGRect {
        guard ratio > 0, box.height > 0 else { return box }
        let size = box.width / box.height > ratio ? CGSize(width: box.height * ratio, height: box.height) : CGSize(width: box.width, height: box.width / ratio)
        return CGRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// The picture in the middle of the page: its neighbours are loaded too.
    static func picture(in page: UIView) -> ImageZoomPicture? {
        let middle = page.convert(CGPoint(x: page.bounds.midX, y: page.bounds.midY), to: nil)
        var stack: [UIView] = [page]
        while let v = stack.popLast() {
            if let p = v as? ImageZoomPicture, p.image != nil, p.bounds.height > 0, p.convert(p.bounds, to: nil).contains(middle) { return p }
            stack.append(contentsOf: v.subviews)
        }
        return nil
    }
}

/// Lies over a thumbnail, clear and untouchable.
final class ImageZoomMark: UIView {
    var place: ImageZoom.Place? { didSet { if place != oldValue { show() } } }
    var radius: CGFloat = 0
    var corners: CACornerMask = .all
    /// Hides the thumbnail, or shows it again.
    var hide: (Bool) -> Void = { _ in }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        show()
    }

    private func show() { if window != nil, let place { ImageZoom.show(self, at: place) } }

    /// Where a picture lands on it. Nil when nothing of it shows.
    var landing: ImageZoom.End? {
        guard let window else { return nil }
        var clip = window.bounds, up = superview
        while let v = up {
            if v is UIScrollView, v.clipsToBounds { clip = clip.intersection(v.convert(v.bounds, to: nil)) }
            up = v.superview
        }
        let rect = convert(bounds, to: nil), seen = rect.intersection(clip)
        return seen.isNull || seen.width < 8 || seen.height < 8 ? nil : .init(rect: rect, clip: clip, radius: radius, corners: corners)
    }
}

extension CACornerMask {
    static let all: CACornerMask = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
}

/// Marks the frame of a full screen picture, drawn whole in it.
public final class ImageZoomPicture: UIView {
    public var image: UIImage?

    public init(_ image: UIImage?) {
        self.image = image
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { nil }

    var rect: CGRect {
        guard let image, image.size.height > 0 else { return .null }
        return convert(ImageZoom.fitted(image.size.width / image.size.height, in: bounds), to: nil)
    }
}

/// Moves the picture of one page. SwiftUI presents and removes the page, always without an animation.
@MainActor
@Observable
final class ImageZoomFlight: NSObject, UIGestureRecognizerDelegate {
    enum Phase { case waiting, opening, open, dragging, closing, closed }

    /// The page keeps its own picture hidden.
    private(set) var flying = true
    @ObservationIgnored private(set) var phase = Phase.waiting
    /// Of the picture on screen: it goes back to its own thumbnail.
    @ObservationIgnored var place: ImageZoom.Place?
    @ObservationIgnored var onClosed: () -> Void = {}
    @ObservationIgnored var reduced: () -> Bool = { FMotion.reduced }

    @ObservationIgnored private weak var page: UIViewController?
    @ObservationIgnored private(set) var stage: Stage?
    @ObservationIgnored private var animator: UIViewPropertyAnimator?
    @ObservationIgnored private weak var hidden: ImageZoomMark?
    @ObservationIgnored private weak var under: UIView?
    @ObservationIgnored private let clock = Clock()
    @ObservationIgnored private var grab: (rect: CGRect, finger: CGPoint)?
    @ObservationIgnored private var pull = Pull.down

    /// How one finger takes the picture away. Every other way belongs to the page.
    enum Pull {
        case down, back

        /// `start`: where the finger touched the page. From its left edge the finger goes back, not to the picture before.
        init?(start: CGPoint, velocity v: CGPoint) {
            if v.y > abs(v.x) { self = .down } else if start.x < 24, v.x > abs(v.y) { self = .back } else { return nil }
        }
    }

    static let seconds = 0.35
    static let fade = 0.18

    /// Before the first frame of the page.
    func attach(_ page: UIViewController) {
        guard self.page == nil else { return }
        self.page = page
        page.view.alpha = 0
        let pan = UIPanGestureRecognizer(target: self, action: #selector(dragged))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        page.view.addGestureRecognizer(pan)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
        pinch.delegate = self
        page.view.addGestureRecognizer(pinch)
        wait(for: 20, last: .null)
    }

    /// The page has its size and its picture after a few frames. Without a picture, the page fades in.
    private func wait(for frames: Int, last: CGRect) {
        clock.after(1) { [weak self] in
            guard let self, phase == .waiting, let page else { return }
            guard page.view.window != nil else { return wait(for: frames, last: last) }
            let mark = place.flatMap(ImageZoom.thumbnail)
            cover()
            guard !reduced(), let mark, mark.landing != nil, frames > 0 else { return fadeIn() }
            guard let p = ImageZoom.picture(in: page.view), let image = p.image, p.rect == last else {
                return wait(for: frames - 1, last: ImageZoom.picture(in: page.view)?.rect ?? .null)
            }
            open(image, from: mark)
        }
    }

    private func open(_ image: UIImage, from mark: ImageZoomMark) {
        guard let from = mark.landing else { return fadeIn() }
        phase = .opening
        lift(image, at: from)
        stage?.isUserInteractionEnabled = true // a tap sends it back
        hide(mark)
        clock.after(2) { [weak self] in // the thumbnail is gone under the image view
            guard let self, phase == .opening else { return }
            goToPage()
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.seconds) { [weak self] in
                if self?.phase == .opening { self?.stage?.isUserInteractionEnabled = false } // the page answers now
            }
        }
    }

    private func goToPage() {
        fly({ [weak self] in self?.whole }, page: 1) { [weak self] _ in self?.arrived() }
    }

    private func arrived() {
        phase = .open
        flying = false
        page?.view.alpha = 1
        let old = stage
        clock.after(2) { [weak self] in // the page has drawn its picture under the image view
            guard let self, phase == .open, stage === old else { return }
            stage?.removeFromSuperview()
            stage = nil
        }
    }

    private func fadeIn() {
        phase = .open
        flying = false
        UIView.animate(withDuration: Self.fade) { self.page?.view.alpha = 1 }
    }

    /// `toThumbnail`: false when the thumbnail goes too.
    func close(toThumbnail: Bool = true) {
        guard phase == .opening || phase == .open || phase == .dragging else { return phase == .waiting ? closed() : () }
        stop()
        let ready = stage != nil && place.flatMap(ImageZoom.thumbnail) === hidden // nothing to draw first
        guard toThumbnail, !reduced(), let mark = place.flatMap(ImageZoom.thumbnail), mark.landing != nil, lift() else { return fadeOut() }
        phase = .closing
        flying = true
        hide(mark)
        clock.after(ready ? 0 : 2) { [weak self, weak mark] in
            guard let self, phase == .closing else { return }
            fly({ [weak mark] in mark?.landing }, page: 0) { [weak self] landed in
                guard let self else { return }
                guard landed else { return fadeOut() } // the thumbnail left the screen during the flight
                hide(nil) // the thumbnail is drawn under the image view, then the image view goes with the page
                clock.after(2) { [weak self] in self?.closed() }
            }
        }
    }

    private func fadeOut() {
        phase = .closing
        hide(nil)
        UIView.animate(withDuration: Self.fade) {
            self.page?.view.alpha = 0
            self.stage?.alpha = 0
        } completion: { _ in self.closed() }
    }

    private func closed() {
        guard phase != .closed else { return }
        phase = .closed
        uncover()
        onClosed()
    }

    /// The page is gone, by its button or because the app removed it.
    func leave() {
        phase = .closed
        uncover()
        clock.stop()
        animator?.stopAnimation(true)
        hide(nil)
        stage?.removeFromSuperview()
        stage = nil
    }

    // MARK: The app under the page

    /// The page is over the app, not in its place: VoiceOver, a keyboard and a finger do not reach what is under it, from its first
    /// frame to its last, invisible or not.
    private func cover() {
        guard under == nil, let view = page?.presentingViewController?.view else { return }
        view.endEditing(true)
        view.accessibilityElementsHidden = true
        view.isUserInteractionEnabled = false
        under = view
    }

    private func uncover() {
        under?.accessibilityElementsHidden = false
        under?.isUserInteractionEnabled = true
        under = nil
    }

    // MARK: The image view

    /// The picture of the page, where it is now.
    private var whole: ImageZoom.End? {
        guard let page, let window = page.view.window, let p = ImageZoom.picture(in: page.view) else { return nil }
        return .init(rect: p.rect, clip: window.bounds)
    }

    /// The image view stands on the picture of the page, unless it is there already.
    private func lift() -> Bool {
        if stage != nil { return true }
        guard let page, let image = ImageZoom.picture(in: page.view)?.image, let whole else { return false }
        lift(image, at: whole)
        return true
    }

    private func lift(_ image: UIImage, at end: ImageZoom.End) {
        guard let page, let box = page.view.superview, let window = page.view.window else { return }
        let new = Stage(image, in: window.bounds)
        new.tapped = { [weak self] in self?.close() }
        box.addSubview(new)
        new.place(end)
        stage = new
    }

    /// `end` is asked again when the picture lands: a rotation or a new text size moved it during the flight. `then` gets false
    /// when there is no end any more.
    private func fly(_ end: @escaping () -> ImageZoom.End?, page alpha: CGFloat, legs: Int = 4, then: @escaping (Bool) -> Void) {
        stop()
        guard let to = end(), legs > 0 else { return then(end() != nil) }
        // It stops at its place without passing it, like every travel of the app.
        let a = UIViewPropertyAnimator(duration: Self.seconds, timingParameters: UISpringTimingParameters(duration: Self.seconds, bounce: 0))
        a.addAnimations {
            self.stage?.place(to)
            self.page?.view.alpha = alpha
        }
        a.addCompletion { [weak self] in
            guard $0 == .end, let self else { return }
            if let now = end(), now.isNear(to) { then(true) } else { fly(end, page: alpha, legs: legs - 1, then: then) }
        }
        animator = a
        a.startAnimation()
    }

    /// Everything stays where it is on screen: the next movement goes on from there.
    private func stop() {
        if animator?.state == .active { animator?.stopAnimation(true) }
        animator = nil
    }

    private func hide(_ mark: ImageZoomMark?) {
        guard mark !== hidden else { return }
        hidden?.hide(false)
        mark?.hide(true)
        hidden = mark
    }

    // MARK: The finger

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let page, phase == .open || phase == .opening else { return false }
        // An enlarged picture moves under the finger instead.
        if let r = ImageZoom.picture(in: page.view)?.rect, r.width > page.view.bounds.width + 1 || r.height > page.view.bounds.height + 1 { return false }
        if let pinch = g as? UIPinchGestureRecognizer { return pinch.scale < 1 } // two fingers that open enlarge the picture
        guard let pan = g as? UIPanGestureRecognizer else { return false }
        let finger = pan.location(in: page.view), t = pan.translation(in: page.view)
        guard let way = Pull(start: CGPoint(x: finger.x - t.x, y: finger.y - t.y), velocity: pan.velocity(in: page.view)) else { return false }
        pull = way
        return true
    }

    /// The pages wait until this one says no: it says so at once for a finger that goes sideways.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other.view is UIScrollView && (g is UIPinchGestureRecognizer ? other is UIPinchGestureRecognizer : other is UIPanGestureRecognizer)
    }

    /// The page listens for the same two fingers to enlarge its picture. It never makes it smaller than the page.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        g is UIPinchGestureRecognizer && !(other.view is UIScrollView) && !(other is UIPanGestureRecognizer)
    }

    @objc private func dragged(_ pan: UIPanGestureRecognizer) {
        let finger = pan.location(in: nil), t = pan.translation(in: nil), v = pan.velocity(in: nil)
        let edge = pull == .back
        switch pan.state {
        case .began: drag(from: CGPoint(x: finger.x - t.x, y: finger.y - t.y))
        case .changed:
            let part = min(max(0, edge ? t.x : t.y) / max((page?.view.bounds.height ?? 0) * 0.5, 1), 1)
            drag(to: finger, scale: 1 - 0.3 * part, gone: part)
        case .ended: release(closes: (edge ? t.x : t.y) + (edge ? v.x : v.y) * 0.15 > 120) // where the finger was going
        case .cancelled, .failed: release(closes: false)
        default: break
        }
    }

    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .began: drag(from: pinch.location(in: nil))
        // With one finger left the middle jumps to it: the picture waits for the end.
        case .changed where pinch.numberOfTouches > 1: drag(to: pinch.location(in: nil), scale: min(max(pinch.scale, 0.3), 1), gone: min(max((1 - pinch.scale) / 0.5, 0), 1))
        case .ended: release(closes: pinch.scale + pinch.velocity * 0.15 < 0.75)
        case .cancelled, .failed: release(closes: false)
        default: break
        }
    }

    func drag(from finger: CGPoint) {
        guard phase == .open || phase == .opening else { return }
        stop()
        phase = .dragging
        grab = nil
        guard !reduced(), lift(), let rect = stage?.rect else { return }
        flying = true
        grab = (rect, finger)
        if let mark = place.flatMap(ImageZoom.thumbnail) { hide(mark) }
    }

    /// The picture stays under the finger and gets smaller; the page fades behind it. `gone`: 1 when nothing of the page is left.
    func drag(to finger: CGPoint, scale s: CGFloat, gone: CGFloat) {
        guard phase == .dragging, let grab, let stage, let page, let window = stage.window else { return }
        let at = CGPoint(x: finger.x - (grab.finger.x - grab.rect.minX) * s, y: finger.y - (grab.finger.y - grab.rect.minY) * s)
        stage.place(.init(rect: CGRect(origin: at, size: CGSize(width: grab.rect.width * s, height: grab.rect.height * s)), clip: window.bounds))
        page.view.alpha = 1 - gone
    }

    func release(closes: Bool) {
        guard phase == .dragging else { return }
        if closes { return close() }
        phase = .opening
        if stage == nil { arrived() } else { goToPage() }
    }

    // MARK: Parts

    /// Over the page: a window for the image view, as large as the place that its thumbnail may use.
    final class Stage: UIView {
        private let window_ = UIView(), picture = UIImageView()
        var tapped: () -> Void = {}

        init(_ image: UIImage, in bounds: CGRect) {
            super.init(frame: bounds)
            autoresizingMask = [.flexibleWidth, .flexibleHeight]
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            accessibilityElementsHidden = true
            window_.clipsToBounds = true
            picture.image = image
            picture.contentMode = .scaleAspectFill // the crop of the thumbnail, then the whole picture
            picture.clipsToBounds = true
            picture.layer.cornerCurve = .continuous
            window_.addSubview(picture)
            addSubview(window_)
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
        }

        required init?(coder: NSCoder) { nil }

        @objc private func tap() { tapped() }

        /// In the window's coordinates.
        func place(_ end: ImageZoom.End) {
            window_.frame = convert(end.clip, from: nil)
            picture.frame = window_.convert(end.rect, from: nil)
            if end.radius > 0 { picture.layer.maskedCorners = end.corners }
            picture.layer.cornerRadius = end.radius
        }

        var rect: CGRect { window_.convert(picture.frame, to: nil) }
    }

    /// Counts frames of the screen: what SwiftUI changes now is drawn after two of them.
    final class Clock: NSObject {
        private var link: CADisplayLink?
        private var waiting: [(frames: Int, run: () -> Void)] = []

        func after(_ frames: Int, _ run: @escaping () -> Void) {
            if frames == 0 { return run() }
            waiting.append((frames, run))
            guard link == nil else { return }
            link = CADisplayLink(target: self, selector: #selector(tick))
            link?.add(to: .main, forMode: .common)
        }

        func stop() {
            waiting = []
            link?.invalidate()
            link = nil
        }

        @objc private func tick() {
            let due = waiting.filter { $0.frames <= 1 }
            waiting = waiting.filter { $0.frames > 1 }.map { ($0.frames - 1, $0.run) }
            due.forEach { $0.run() }
            if waiting.isEmpty { stop() }
        }
    }
}

// MARK: - SwiftUI

extension EnvironmentValues {
    /// The picture of a page is on its way: the page does not draw it.
    @Entry var imageZoomFlying = false
}

/// A full screen page of pictures that comes out of a thumbnail and goes back into it. In a `fullScreenCover`, shown with
/// `withImageZoom`. The page closes itself with the action it gets; `onClosed` then removes it.
public struct ImageZoomCover<Page: View>: View {
    private let place: ImageZoom.Place
    private let onClosed: () -> Void
    private let page: (@escaping (_ toThumbnail: Bool) -> Void) -> Page
    @State private var flight = ImageZoomFlight()

    /// `id`: of the picture on screen, as its thumbnail says it with `imageZoomSource`.
    public init(_ id: some Hashable, in space: some Hashable, onClosed: @escaping () -> Void, @ViewBuilder page: @escaping (@escaping (_ toThumbnail: Bool) -> Void) -> Page) {
        place = .init(space: AnyHashable(space), id: AnyHashable(id))
        self.onClosed = onClosed
        self.page = page
    }

    public var body: some View {
        page { flight.close(toThumbnail: $0) }
            .environment(\.imageZoomFlying, flight.flying)
            .background(ImageZoomHost(flight: flight, place: place, onClosed: onClosed).frame(width: 0, height: 0).accessibilityHidden(true))
            .presentationBackground(.clear)
    }
}

private struct ImageZoomHost: UIViewControllerRepresentable {
    let flight: ImageZoomFlight
    let place: ImageZoom.Place
    let onClosed: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller(flight) }

    func updateUIViewController(_ controller: Controller, context: Context) {
        flight.place = place
        flight.onClosed = { withImageZoom(onClosed) }
        controller.attach()
    }

    final class Controller: UIViewController {
        private let flight: ImageZoomFlight

        init(_ flight: ImageZoomFlight) {
            self.flight = flight
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            attach()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            attach()
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            var top: UIViewController = self
            while let up = top.parent { top = up }
            // Not when another full screen page only lies over it.
            if top.presentedViewController == nil { flight.leave() }
        }

        func attach() {
            var top = parent
            while let up = top?.parent { top = up }
            if let top { flight.attach(top) }
        }
    }
}

/// Shows or removes the page of `ImageZoomCover`: the page has its own movement.
@MainActor public func withImageZoom(_ change: () -> Void) {
    var t = Transaction()
    t.disablesAnimations = true
    withTransaction(t, change)
}

private struct ImageZoomSourceMark: UIViewRepresentable {
    let place: ImageZoom.Place
    let radius: CGFloat
    let corners: CACornerMask
    @Binding var hidden: Bool

    func makeUIView(context: Context) -> ImageZoomMark {
        let v = ImageZoomMark()
        v.isUserInteractionEnabled = false
        v.isAccessibilityElement = false
        return v
    }

    func updateUIView(_ view: ImageZoomMark, context: Context) {
        (view.radius, view.corners, view.place) = (radius, corners, place)
        let hidden = $hidden
        view.hide = { now in withImageZoom { hidden.wrappedValue = now } }
    }
}

private struct ImageZoomSource: ViewModifier {
    let place: ImageZoom.Place
    let radius: CGFloat
    let corners: CACornerMask
    @State private var hidden = false

    func body(content: Content) -> some View {
        content
            .opacity(hidden ? 0 : 1)
            .background(ImageZoomSourceMark(place: place, radius: radius, corners: corners, hidden: $hidden).accessibilityHidden(true))
    }
}

private struct ImageZoomPictureMark: UIViewRepresentable {
    let image: UIImage
    func makeUIView(context: Context) -> ImageZoomPicture { ImageZoomPicture(image) }
    func updateUIView(_ view: ImageZoomPicture, context: Context) { view.image = image }
}

private struct ImageZoomFlying: ViewModifier {
    @Environment(\.imageZoomFlying) private var flying
    func body(content: Content) -> some View { content.opacity(flying ? 0 : 1) }
}

public extension View {
    /// The thumbnail that a full screen picture grows out of and closes into.
    func imageZoomSource(_ id: some Hashable, in space: some Hashable, cornerRadius: CGFloat = 0, corners: CACornerMask = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]) -> some View {
        modifier(ImageZoomSource(place: .init(space: AnyHashable(space), id: AnyHashable(id)), radius: cornerRadius, corners: corners))
    }

    /// The picture of a full screen page, drawn whole in this frame.
    func imageZoomPicture(_ image: UIImage) -> some View {
        background(ImageZoomPictureMark(image: image).accessibilityHidden(true)).hiddenInImageZoom()
    }

    /// The same for a picture that places its own `ImageZoomPicture`.
    func hiddenInImageZoom() -> some View { modifier(ImageZoomFlying()) }
}
#endif
