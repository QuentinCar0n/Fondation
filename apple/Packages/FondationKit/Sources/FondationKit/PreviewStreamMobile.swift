import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// iPhone chrome of the server browser viewer (PreviewStreamView with `mobileChrome`).
// T3 PreviewStreamWebView.tsx 366-385 shows a plain "Watching / Take control" row above a page
// letterboxed at the agent's desktop size. Fondation keeps the same control protocol and labels
// ("Take control", "Release control" in the tab menu) and adds, on the phone:
// - a floating Liquid Glass bar that says who drives the page ("Agent is driving", "You're driving"),
//   with one toggle ("Take control" / "Give back to agent"), haptics and a spring morph;
// - a page that fills the pane at the phone's CSS size and Retina scale, with pinch zoom and
//   double tap zoom;
// - while the user only watches, taps on the page stay on the phone and show a hint instead.

/// Who drives the remote tab, from the stream's `control` message.
public enum PreviewDriveMode: Equatable, Sendable {
    case connecting, readOnly, agent, watching, otherViewer, you

    /// Accent of "You're driving" and of the take button.
    public static let driveTint = Color(red: 0.93, green: 0.45, blue: 0.29)

    public init(_ c: PreviewStreamControlState?) {
        guard let c else { self = .connecting; return }
        if !c.canOperate { self = .readOnly; return }
        switch c.controller {
        case "you": self = .you
        case "agent": self = .agent
        case "another-viewer": self = .otherViewer
        default: self = .watching
        }
    }

    public var title: String {
        switch self {
        case .connecting: return "Connecting..."
        case .readOnly: return "Read-only"
        case .agent: return "Agent is driving"
        case .watching: return "Watching"
        case .otherViewer: return "Another viewer is driving"
        case .you: return "You're driving"
        }
    }

    public var detail: String? {
        switch self {
        case .agent, .watching: return "Take control to use the page"
        case .otherViewer, .readOnly: return "You can only watch"
        case .you: return "Taps go to the page"
        case .connecting: return nil
        }
    }

    var symbol: String {
        switch self {
        case .connecting: return "antenna.radiowaves.left.and.right"
        case .readOnly: return "lock.fill"
        case .agent: return "sparkles"
        case .watching: return "eye.fill"
        case .otherViewer: return "person.2.fill"
        case .you: return "hand.point.up.left.fill"
        }
    }

    var tint: Color {
        switch self {
        case .agent: return FondationPalette.workingBlue
        case .you: return PreviewDriveMode.driveTint
        default: return .secondary
        }
    }

    /// The take button shows (enabled or not) in these modes.
    var offersTake: Bool { self == .agent || self == .watching || self == .otherViewer }
}

/// Floating glass bar: driving status on the left, the control toggle on the right.
public struct PreviewDriveBar: View {
    let mode: PreviewDriveMode
    /// Bumped when the user taps the page while watching: the take button bounces.
    let nudge: Int
    let onTake: () -> Void
    let onGiveBack: () -> Void
    @Namespace private var glass

    public init(mode: PreviewDriveMode, nudge: Int = 0, onTake: @escaping () -> Void, onGiveBack: @escaping () -> Void) {
        self.mode = mode
        self.nudge = nudge
        self.onTake = onTake
        self.onGiveBack = onGiveBack
    }

    public var body: some View {
        container {
            HStack(spacing: 10) {
                status
                if mode.offersTake {
                    Button(action: onTake) {
                        Label("Take control", systemImage: "hand.raised.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(1).fixedSize()
                            .padding(.horizontal, 6).frame(height: 36)
                            .symbolEffect(.bounce, value: nudge)
                    }
                    .driveProminentGlass()
                    .disabled(mode == .otherViewer)
                    .driveGlassID("action", in: glass)
                    .accessibilityIdentifier("previewStreamTake")
                    .transition(.blurReplace)
                } else if mode == .you {
                    Button(action: onGiveBack) {
                        Label("Give back to agent", systemImage: "arrow.uturn.backward")
                            .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                            .lineLimit(1).fixedSize()
                            .padding(.horizontal, 6).frame(height: 36)
                    }
                    .driveGlassButton()
                    .driveGlassID("action", in: glass)
                    .accessibilityIdentifier("previewStreamRelease")
                    .transition(.blurReplace)
                }
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.82), value: mode)
        .sensoryFeedback(trigger: mode) { old, new in
            if new == .you { return .impact(weight: .medium) }
            if old == .you { return .impact(weight: .light) }
            if new == .agent && old != .connecting { return .selection }
            return nil
        }
        .sensoryFeedback(.warning, trigger: nudge)
    }

    private var status: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(mode.tint.opacity(mode == .you || mode == .agent ? 0.22 : 0.12))
                Image(systemName: mode.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(mode.tint == .secondary ? Color.primary.opacity(0.7) : mode.tint)
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffect(.pulse, options: .repeating, isActive: mode == .agent)
            }
            .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(mode.title)
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(.primary)
                    .contentTransition(.interpolate)
                    .accessibilityIdentifier("previewStreamControlLabel")
                if let d = mode.detail {
                    Text(d).font(.system(size: 11)).foregroundStyle(.secondary)
                        .contentTransition(.interpolate)
                }
            }
            .lineLimit(1).minimumScaleFactor(0.85)
        }
        .padding(.leading, 8).padding(.trailing, 14)
        .frame(height: 48)
        .frame(maxWidth: .infinity, alignment: .leading)
        .driveGlass(Capsule())
        .driveGlassID("status", in: glass)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func container<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            GlassEffectContainer(spacing: 10) { c() }
        } else {
            c()
        }
    }
}

/// Short hint over the page when a tap is kept from it (the user is only watching).
struct PreviewWatchHint: View {
    let mode: PreviewDriveMode
    var body: some View {
        Label(mode == .otherViewer || mode == .readOnly ? "You can only watch this tab" : "Take control to interact",
              systemImage: "hand.raised.slash")
            .font(.system(size: 14, weight: .semibold))
            .padding(.horizontal, 16).frame(height: 40)
            .driveGlass(Capsule())
            .transition(.scale(scale: 0.85).combined(with: .opacity))
            .accessibilityAddTraits(.isStaticText)
    }
}

extension View {
    /// Dark-tinted glass: the bar floats over any page, light or dark, and its text stays readable.
    @ViewBuilder func driveGlass<S: Shape>(_ shape: S) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            self.glassEffect(.regular.tint(Color.black.opacity(0.7)), in: shape)
                .environment(\.colorScheme, .dark)
        } else {
            self.background(.regularMaterial, in: shape).environment(\.colorScheme, .dark)
        }
    }

    @ViewBuilder func driveGlassID(_ id: String, in ns: Namespace.ID) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            self.glassEffectID(id, in: ns)
        } else {
            self
        }
    }

    @ViewBuilder func driveProminentGlass() -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            self.buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(PreviewDriveMode.driveTint)
        } else {
            self.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(PreviewDriveMode.driveTint)
        }
    }

    @ViewBuilder func driveGlassButton() -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            self.buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(Color.black.opacity(0.62))
        } else {
            self.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(Color.black.opacity(0.62))
        }
    }
}

#if os(iOS)
/// Scroll view that zooms the frame: pinch and double tap zoom, pan once zoomed. While the user
/// drives, one finger scrolls the page and two fingers pan the zoomed frame.
final class PreviewZoomScrollView: UIScrollView, UIScrollViewDelegate {
    let content = UIView()
    let imageView = UIImageView()
    private var laidOut: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 5
        bouncesZoom = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .clear
        imageView.contentMode = .scaleAspectFit
        imageView.layer.minificationFilter = .trilinear
        content.addSubview(imageView)
        addSubview(content)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOut else { return }
        laidOut = bounds.size
        zoomScale = 1
        content.frame = CGRect(origin: .zero, size: bounds.size)
        imageView.frame = content.bounds
        contentSize = bounds.size
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }

    func toggleZoom(at p: CGPoint) {
        if zoomScale > 1.01 { setZoomScale(1, animated: true); return }
        let s: CGFloat = 2.5
        let w = bounds.width / s, h = bounds.height / s
        zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
    }
}

/// The frame in a zoomable scroll view. Points handed back are in the unzoomed pane (content) space.
struct PreviewStreamZoomCanvas: UIViewRepresentable {
    let image: CGImage?
    let pixelScale: CGFloat
    let driving: Bool
    let accessibilityName: String
    /// Tap on the page while driving: point in the pane, pane size.
    let onTap: (CGPoint, CGSize) -> Void
    /// Scroll while driving: start point, pane size, delta in pane points (page direction).
    let onScroll: (CGPoint, CGSize, CGFloat, CGFloat) -> Void
    /// Tap kept from the page while watching.
    let onBlockedTap: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PreviewZoomScrollView {
        let v = PreviewZoomScrollView()
        context.coordinator.attach(v)
        return v
    }

    func updateUIView(_ v: PreviewZoomScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        if v.imageView.image?.cgImage !== image {
            v.imageView.image = image.map { UIImage(cgImage: $0, scale: pixelScale, orientation: .up) }
        }
        v.imageView.isAccessibilityElement = true
        v.imageView.accessibilityLabel = accessibilityName
        c.setDriving(driving)
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: PreviewStreamZoomCanvas
        private weak var view: PreviewZoomScrollView?
        private let tap = UITapGestureRecognizer()
        private let doubleTap = UITapGestureRecognizer()
        private let pan = UIPanGestureRecognizer()
        private var driving = false
        private var start: CGPoint = .zero
        private var last: CGPoint = .zero
        private var pending: CGPoint = .zero
        private var momentum: Task<Void, Never>?

        init(_ parent: PreviewStreamZoomCanvas) { self.parent = parent }

        func attach(_ v: PreviewZoomScrollView) {
            view = v
            doubleTap.numberOfTapsRequired = 2
            doubleTap.addTarget(self, action: #selector(onDoubleTap(_:)))
            tap.addTarget(self, action: #selector(onTap(_:)))
            tap.delegate = self
            pan.maximumNumberOfTouches = 1
            pan.addTarget(self, action: #selector(onPan(_:)))
            v.content.addGestureRecognizer(doubleTap)
            v.content.addGestureRecognizer(tap)
            v.content.addGestureRecognizer(pan)
            setDriving(parent.driving, force: true)
        }

        func setDriving(_ on: Bool, force: Bool = false) {
            guard force || on != driving else { return }
            driving = on
            pan.isEnabled = on
            doubleTap.isEnabled = !on
            view?.panGestureRecognizer.minimumNumberOfTouches = on ? 2 : 1
            if !on { momentum?.cancel() }
        }

        // Single tap waits for a double tap only while watching (double tap zooms then).
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
            g === tap && other === doubleTap && !driving
        }

        @objc private func onTap(_ g: UITapGestureRecognizer) {
            guard let v = view else { return }
            if driving { parent.onTap(g.location(in: v.content), v.content.bounds.size) } else { parent.onBlockedTap() }
        }

        @objc private func onDoubleTap(_ g: UITapGestureRecognizer) {
            guard let v = view else { return }
            v.toggleZoom(at: g.location(in: v.content))
        }

        @objc private func onPan(_ g: UIPanGestureRecognizer) {
            guard let v = view, driving else { return }
            switch g.state {
            case .began:
                momentum?.cancel()
                start = g.location(in: v.content)
                last = .zero
                pending = .zero
            case .changed:
                let t = g.translation(in: v.content)
                pending.x += t.x - last.x
                pending.y += t.y - last.y
                last = t
                if abs(pending.x) + abs(pending.y) >= 2 { flush(v) }
            case .ended:
                flush(v)
                coast(g.velocity(in: v.content), v)
            default:
                pending = .zero
            }
        }

        private func flush(_ v: PreviewZoomScrollView) {
            guard pending != .zero else { return }
            parent.onScroll(start, v.content.bounds.size, -pending.x, -pending.y)
            pending = .zero
        }

        /// Momentum after a flick, like a native scroll view: the page keeps moving and slows down.
        private func coast(_ velocity: CGPoint, _ v: PreviewZoomScrollView) {
            momentum?.cancel()
            var vel = velocity
            guard hypot(vel.x, vel.y) > 200 else { return }
            let origin = start
            momentum = Task { @MainActor [weak self, weak v] in
                while !Task.isCancelled, hypot(vel.x, vel.y) > 40 {
                    try? await Task.sleep(for: .milliseconds(16))
                    guard let self, let v, !Task.isCancelled else { return }
                    self.parent.onScroll(origin, v.content.bounds.size, -vel.x * 0.016, -vel.y * 0.016)
                    vel.x *= 0.94
                    vel.y *= 0.94
                }
            }
        }
    }
}
#endif
