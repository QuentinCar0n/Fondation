import AVFoundation
import FondationKit
import QuartzCore
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// Bureau à distance : vue plein écran qui montre et pilote le Mac (spec 8). Vidéo en ajustement
// (aspect fit), zoom et déplacement locaux à deux doigts, modes trackpad (par défaut) et direct,
// barre d'outils (clavier et touches collantes, écran, coller, mode, qualité, arrêt), clavier
// matériel par `pressesBegan`/`pressesEnded`, presse-papiers du Mac proposé avec « Copy ».
// iOS d'abord ; sur macOS la vue compile avec une entrée réduite (survol, clic, défilement).

/// Géométrie de la vue (pure, testée) : rectangle de la vidéo selon zoom et déplacement.
struct DesktopViewport: Equatable {
    var container: CGSize
    var video: CGSize
    var zoom: CGFloat = 1
    var pan: CGSize = .zero

    static let maxZoom: CGFloat = 6

    /// Vidéo ajustée au conteneur, zoom 1.
    var fit: CGRect {
        guard video.width > 0, video.height > 0, container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let s = min(container.width / video.width, container.height / video.height)
        let size = CGSize(width: video.width * s, height: video.height * s)
        return CGRect(x: (container.width - size.width) / 2, y: (container.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    /// Rectangle affiché de la vidéo.
    var rect: CGRect {
        let f = fit
        let size = CGSize(width: f.width * zoom, height: f.height * zoom)
        let cx = container.width / 2 + pan.width, cy = container.height / 2 + pan.height
        return CGRect(x: cx - size.width / 2, y: cy - size.height / 2, width: size.width, height: size.height)
    }

    /// Point de la vue vers fraction de la vidéo, borné à 0...1.
    func normalize(_ p: CGPoint) -> CGPoint {
        let r = rect
        guard r.width > 0, r.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: min(max((p.x - r.minX) / r.width, 0), 1), y: min(max((p.y - r.minY) / r.height, 0), 1))
    }

    /// Zoom relatif autour d'un point de la vue : ce point reste sous les doigts.
    mutating func zoom(by scale: CGFloat, anchor a: CGPoint) {
        let r = rect
        guard r.width > 0, r.height > 0, scale.isFinite, scale > 0 else { return }
        let z = min(max(zoom * scale, 1), Self.maxZoom)
        let u = CGPoint(x: (a.x - r.minX) / r.width, y: (a.y - r.minY) / r.height)
        let f = fit
        let size = CGSize(width: f.width * z, height: f.height * z)
        let origin = CGPoint(x: a.x - u.x * size.width, y: a.y - u.y * size.height)
        zoom = z
        pan = CGSize(width: origin.x + size.width / 2 - container.width / 2,
                     height: origin.y + size.height / 2 - container.height / 2)
        clamp()
    }

    mutating func pan(dx: CGFloat, dy: CGFloat) {
        pan.width += dx
        pan.height += dy
        clamp()
    }

    /// Garde la position (fraction de la vidéo) visible, avec une marge, quand la vue est zoomée.
    mutating func follow(_ n: CGPoint, margin: CGFloat = 40) {
        guard zoom > 1 else { return }
        let r = rect
        let p = CGPoint(x: r.minX + n.x * r.width, y: r.minY + n.y * r.height)
        var dx: CGFloat = 0, dy: CGFloat = 0
        if p.x < margin { dx = margin - p.x } else if p.x > container.width - margin { dx = container.width - margin - p.x }
        if p.y < margin { dy = margin - p.y } else if p.y > container.height - margin { dy = container.height - margin - p.y }
        if dx != 0 || dy != 0 { pan(dx: dx, dy: dy) }
    }

    /// Pas de bande vide quand la vidéo dépasse ; centrée quand elle tient.
    mutating func clamp() {
        let f = fit
        let w = f.width * zoom, h = f.height * zoom
        let mx = max(0, (w - container.width) / 2), my = max(0, (h - container.height) / 2)
        pan.width = min(max(pan.width, -mx), mx)
        pan.height = min(max(pan.height, -my), my)
        if zoom <= 1 { pan = .zero }
    }
}

public struct RemoteDesktopView: View {
    let store: FondationStoreViewModel
    let onClose: () -> Void

    @State private var stream: DesktopStream?
    @State private var mode: DesktopTouchMachine.Mode = .trackpad
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var keyboardShown = false
    @State private var sticky: Set<DesktopModifier> = []
    @State private var quality: DesktopQuality?
    /// E2E hook: the permissions card without a stream (DesktopPermissionsCard.testPermissions).
    @State private var testPermissions = false
    @Environment(\.scenePhase) private var scenePhase

    public init(store: FondationStoreViewModel, onClose: @escaping () -> Void) {
        self.store = store
        self.onClose = onClose
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if testPermissions {
                DesktopPermissionsCard(store: store, onGranted: { testPermissions = false; startStream() }, onClose: close)
            } else if let stream {
                GeometryReader { geo in
                    let vp = viewport(geo.size, stream)
                    let r = vp.rect
                    DesktopLayerView(layer: stream.layer)
                        .frame(width: r.width, height: r.height)
                        .position(x: r.midX, y: r.midY)
                        .opacity(stream.hasVideo ? 1 : 0)
                    inputSurface(stream, vp)
                }
                .clipped()
                overlay(stream)
            } else {
                ProgressView().tint(.white)
            }
        }
        .safeAreaInset(edge: .top) {
            if let text = stream?.clipboardOffer { clipboardChip(text) }
        }
        .safeAreaInset(edge: .bottom) {
            if let stream { toolbar(stream) }
        }
        .preferredColorScheme(.dark)
        #if os(iOS)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        #endif
        .task {
            #if DEBUG
            if UserDefaults.standard.string(forKey: "FONDATION_TEST_DESKTOP_PERMISSIONS") != nil, stream == nil {
                testPermissions = true
                return
            }
            #endif
            startStream()
        }
        .onDisappear { stream?.stop() }
        .onChange(of: scenePhase) { _, phase in
            // Retour au premier plan après une coupure : nouvelle tentative.
            if phase == .active, let s = stream, case .ended(.connectionLost) = s.state { s.retry() }
        }
        .onChange(of: stream?.state) { _, st in
            if st == .live, let q = quality { stream?.send(q.command) }
        }
    }

    private func viewport(_ size: CGSize, _ s: DesktopStream) -> DesktopViewport {
        var vp = DesktopViewport(container: size, video: s.videoSize ?? size, zoom: zoom, pan: pan)
        vp.clamp()
        return vp
    }

    private func applyLocal(_ size: CGSize, _ s: DesktopStream, _ change: (inout DesktopViewport) -> Void) {
        var vp = viewport(size, s)
        change(&vp)
        zoom = vp.zoom
        pan = vp.pan
    }

    // MARK: Entrée

    @ViewBuilder
    private func inputSurface(_ s: DesktopStream, _ vp: DesktopViewport) -> some View {
        #if os(iOS)
        DesktopTouchSurface(
            stream: s, mode: mode, viewport: vp, keyboardShown: keyboardShown, sticky: sticky,
            displaySize: displaySize(s), displayID: s.display,
            onLocal: { out in
                applyLocal(vp.container, s) { v in
                    switch out {
                    case let .zoom(scale, anchor): v.zoom(by: scale, anchor: anchor)
                    case let .pan(dx, dy): v.pan(dx: dx, dy: dy)
                    case let .cursor(n): v.follow(n)
                    case .send: break
                    }
                }
            },
            onStickyUsed: { sticky = [] }
        )
        #else
        Color.clear
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let p) = phase {
                    let n = vp.normalize(p)
                    s.send(.pointer(phase: .move, x: n.x, y: n.y, button: .left, clicks: nil))
                }
            }
            .gesture(SpatialTapGesture(count: 1).onEnded { v in
                let n = vp.normalize(v.location)
                s.send([.pointer(phase: .down, x: n.x, y: n.y, button: .left, clicks: 1),
                        .pointer(phase: .up, x: n.x, y: n.y, button: .left, clicks: 1)])
            })
        #endif
    }

    private func displaySize(_ s: DesktopStream) -> CGSize {
        if let d = s.currentDisplay, d.width > 0, d.height > 0 { return CGSize(width: d.width, height: d.height) }
        return s.videoSize ?? CGSize(width: 1440, height: 900)
    }

    // MARK: États

    @ViewBuilder
    private func overlay(_ s: DesktopStream) -> some View {
        switch s.state {
        case .connecting:
            statusCard(icon: nil, text: "Connecting to the Mac…")
        case .waitingConsent:
            DesktopApprovalWaitCard(wait: s.wait, deadline: s.waitDeadline) { close() }
        case .live:
            if !s.hasVideo { statusCard(icon: nil, text: "Starting the screen…") }
        case .locked:
            statusCard(icon: "lock", text: "The Mac is locked.")
        case .ended(.permissionMissing):
            // Actionable: what is off, where, "Show on Mac", and the stream once it's on.
            DesktopPermissionsCard(store: store, onGranted: { s.retry() }, onClose: close)
        case .ended(let r):
            VStack(spacing: 12) {
                Image(systemName: icon(r)).font(.system(size: 28)).foregroundStyle(.white.opacity(0.85))
                    .padding(.bottom, 2)
                Text(r.title).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                Text(r.message).font(.system(size: 14)).foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center).frame(maxWidth: 300)
                HStack(spacing: 10) {
                    Button("Close") { close() }.buttonStyle(.bordered)
                    if r.canRetry {
                        Button(r.asksAgain ? "Ask again" : "Try again") { s.retry() }.fAccentProminentButton(glass: false)
                    }
                }
                .padding(.top, 6)
            }
            .padding(24)
            .frame(maxWidth: 360)
            .fondationGlass(RoundedRectangle(cornerRadius: 26, style: .continuous),
                            fallback: Color.black.opacity(0.55), border: .white.opacity(0.12))
            .accessibilityElement(children: .contain)
        }
    }

    private func icon(_ r: DesktopStream.EndReason) -> String {
        switch r {
        case .disabled: "desktopcomputer.trianglebadge.exclamationmark"
        case .unavailable: "exclamationmark.triangle"
        case .permissionMissing: "lock.shield"
        case .denied: "hand.raised.slash"
        case .noAnswer: "clock.badge.exclamationmark"
        case .notAllowed: "person.badge.key"
        case .stopped: "stop.circle"
        case .connectionLost: "wifi.exclamationmark"
        #if os(iOS)
        case .notConnected: "faceid"
        #else
        case .notConnected: "touchid"
        #endif
        }
    }

    private func statusCard(icon: String?, text: String) -> some View {
        VStack(spacing: 12) {
            if let icon {
                Image(systemName: icon).font(.system(size: 26)).foregroundStyle(.white.opacity(0.8))
            } else {
                ProgressView().tint(.white)
            }
            Text(text).font(.system(size: 15)).foregroundStyle(.white).multilineTextAlignment(.center)
        }
        .padding(22)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .allowsHitTesting(false)
    }

    // MARK: Presse-papiers

    private func clipboardChip(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.on.clipboard").font(.system(size: 13))
            Text(text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " "))
                .font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: 220, alignment: .leading)
            Button("Copy") {
                copyToDevice(text)
                stream?.clipboardOffer = nil
            }
            .font(.system(size: 13, weight: .semibold))
            Button { stream?.clipboardOffer = nil } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)) }
                .accessibilityLabel("Dismiss")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.top, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mac clipboard")
    }

    private func copyToDevice(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    private func deviceClipboard() -> String? {
        #if os(iOS)
        UIPasteboard.general.string
        #elseif os(macOS)
        NSPasteboard.general.string(forType: .string)
        #endif
    }

    // MARK: Barre d'outils

    private func toolbar(_ s: DesktopStream) -> some View {
        VStack(spacing: 8) {
            if keyboardShown { keyRow(s) }
            HStack(spacing: 4) {
                toolButton("Stop", icon: "stop.fill", tint: .red) { close() }
                #if os(iOS)
                toolButton(keyboardShown ? "Hide keyboard" : "Keyboard", icon: keyboardShown ? "keyboard.chevron.compact.down" : "keyboard") {
                    keyboardShown.toggle()
                    if !keyboardShown { sticky = [] }
                }
                #endif
                Menu {
                    ForEach(s.displays) { d in
                        Button {
                            s.selectDisplay(d.id)
                        } label: {
                            if d.id == s.display { Label(d.name, systemImage: "checkmark") } else { Text(d.name) }
                        }
                    }
                } label: { toolLabel("Display", icon: "display") }
                .disabled(s.displays.count < 2)
                toolButton("Paste to Mac", icon: "doc.on.clipboard") {
                    guard let text = deviceClipboard(), !text.isEmpty else { return }
                    // Le presse-papiers du Mac reçoit le texte, puis Cmd V le colle.
                    s.send([.clipboard(text),
                            .key(code: DesktopKeyMap.Mac.v, down: true, mods: [.cmd]),
                            .key(code: DesktopKeyMap.Mac.v, down: false, mods: [.cmd])])
                }
                .disabled(s.state != .live)
                #if os(iOS)
                Menu {
                    Picker("Mode", selection: $mode) {
                        Label("Trackpad", systemImage: "rectangle.and.hand.point.up.left").tag(DesktopTouchMachine.Mode.trackpad)
                        Label("Direct touch", systemImage: "hand.point.up.left").tag(DesktopTouchMachine.Mode.direct)
                    }
                } label: {
                    toolLabel(mode == .trackpad ? "Trackpad" : "Direct touch",
                              icon: mode == .trackpad ? "rectangle.and.hand.point.up.left" : "hand.point.up.left")
                }
                #endif
                Menu {
                    Picker("Quality", selection: Binding(get: { quality }, set: { q in
                        quality = q
                        if let q { s.send(q.command) }
                    })) {
                        ForEach(DesktopQuality.allCases) { q in Text(q.title).tag(DesktopQuality?.some(q)) }
                    }
                    if let rtt = s.rttMs { Text("Latency \(rtt) ms") }
                    if let c = s.codec { Text(c == .hevc ? "HEVC" : "H.264") }
                } label: {
                    Text("\(Int(s.fps)) fps")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(minWidth: 52, minHeight: 36)
                        .accessibilityLabel("Quality, \(Int(s.fps)) frames per second")
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.ultraThinMaterial, in: Capsule())
        }
        .padding(.bottom, 6)
    }

    private func keyRow(_ s: DesktopStream) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                keyCap("esc") { tap(s, DesktopKeyMap.Mac.escape) }
                keyCap("tab") { tap(s, DesktopKeyMap.Mac.tab) }
                modCap("⌘", .cmd, "Command")
                modCap("⌥", .opt, "Option")
                modCap("⌃", .ctrl, "Control")
                modCap("⇧", .shift, "Shift")
                keyCap("←", label: "Left arrow") { tap(s, DesktopKeyMap.Mac.leftArrow) }
                keyCap("↑", label: "Up arrow") { tap(s, DesktopKeyMap.Mac.upArrow) }
                keyCap("↓", label: "Down arrow") { tap(s, DesktopKeyMap.Mac.downArrow) }
                keyCap("→", label: "Right arrow") { tap(s, DesktopKeyMap.Mac.rightArrow) }
            }
            .padding(.horizontal, 10)
        }
        .frame(height: 40)
    }

    /// Touche de la barre : appui et relâchement avec les modificateurs collants, puis ils retombent.
    private func tap(_ s: DesktopStream, _ code: UInt16) {
        s.send([.key(code: code, down: true, mods: sticky), .key(code: code, down: false, mods: sticky)])
        sticky = []
    }

    private func keyCap(_ text: String, label: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.system(size: 14, weight: .medium)).foregroundStyle(.white)
                .frame(minWidth: 40, minHeight: 34)
                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label ?? text)
    }

    private func modCap(_ text: String, _ m: DesktopModifier, _ label: String) -> some View {
        let on = sticky.contains(m)
        return Button {
            if on { sticky.remove(m) } else { sticky.insert(m) }
        } label: {
            Text(text).font(.system(size: 15, weight: .medium)).foregroundStyle(on ? .black : .white)
                .frame(minWidth: 40, minHeight: 34)
                .background(on ? Color.white : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func toolButton(_ title: String, icon: String, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) { toolLabel(title, icon: icon, tint: tint) }
            .buttonStyle(.plain)
    }

    private func toolLabel(_ title: String, icon: String, tint: Color = .white) -> some View {
        Image(systemName: icon).font(.system(size: 16, weight: .medium)).foregroundStyle(tint)
            .frame(width: 44, height: 36)
            .contentShape(Rectangle())
            .accessibilityLabel(title)
    }

    private func startStream() {
        guard stream == nil else { return }
        let s = store.desktopStream()
        stream = s
        s.start()
    }

    private func close() {
        stream?.stop()
        onClose()
    }
}

// MARK: - Calque vidéo

#if os(macOS)
struct DesktopLayerView: NSViewRepresentable {
    let layer: CALayer
    func makeNSView(context: Context) -> DeviceVideoLayerView.LayerHost {
        let v = DeviceVideoLayerView.LayerHost()
        v.wantsLayer = true
        v.layer = CALayer()
        v.hosted = layer
        v.layer?.addSublayer(layer)
        return v
    }
    func updateNSView(_ v: DeviceVideoLayerView.LayerHost, context: Context) { v.needsLayout = true }
}
#else
struct DesktopLayerView: UIViewRepresentable {
    let layer: CALayer
    func makeUIView(context: Context) -> DeviceVideoLayerView.LayerHost {
        let v = DeviceVideoLayerView.LayerHost()
        v.hosted = layer
        v.layer.addSublayer(layer)
        v.isUserInteractionEnabled = false
        return v
    }
    func updateUIView(_ v: DeviceVideoLayerView.LayerHost, context: Context) { v.setNeedsLayout() }
}
#endif

// MARK: - Surface tactile et clavier (iOS)

#if os(iOS)
struct DesktopTouchSurface: UIViewRepresentable {
    let stream: DesktopStream
    let mode: DesktopTouchMachine.Mode
    let viewport: DesktopViewport
    let keyboardShown: Bool
    let sticky: Set<DesktopModifier>
    let displaySize: CGSize
    let displayID: UInt32?
    let onLocal: (DesktopTouchMachine.Output) -> Void
    let onStickyUsed: () -> Void

    func makeUIView(context: Context) -> DesktopInputView {
        let v = DesktopInputView()
        update(v)
        DispatchQueue.main.async { _ = v.becomeFirstResponder() }
        return v
    }

    func updateUIView(_ v: DesktopInputView, context: Context) { update(v) }

    private func update(_ v: DesktopInputView) {
        if v.stream !== stream {
            v.stream = stream
            stream.onCursor = { [weak v] p in v?.remoteCursor(p) }
        }
        v.onLocal = onLocal
        v.onStickyUsed = onStickyUsed
        v.sticky = sticky
        v.viewport = viewport
        v.setMode(mode)
        v.machine.displaySize = displaySize
        let vp = viewport
        v.machine.normalize = { vp.normalize($0) }
        if v.displayID != displayID {
            v.displayID = displayID
            v.machine.cursorSynced = false
        }
        v.setKeyboardShown(keyboardShown)
    }

    static func dismantleUIView(_ v: DesktopInputView, coordinator: ()) {
        v.cancelAll()
    }
}

/// Reçoit les doigts, le survol et le défilement du trackpad de l'iPad, et le clavier (logiciel
/// et matériel). Toujours premier répondeur : le clavier logiciel n'apparaît que sur demande
/// (`inputView` vide sinon), le clavier matériel passe par `pressesBegan`.
final class DesktopInputView: UIView, UIKeyInput {
    weak var stream: DesktopStream?
    var machine = DesktopTouchMachine()
    var viewport = DesktopViewport(container: .zero, video: .zero)
    var sticky: Set<DesktopModifier> = []
    var displayID: UInt32?
    var onLocal: (DesktopTouchMachine.Output) -> Void = { _ in }
    var onStickyUsed: () -> Void = {}

    private var fingers: [UITouch] = []
    private var pointerTouch: UITouch?
    private var pointerButton: DesktopButton = .left
    private var tickTask: Task<Void, Never>?
    private var keyboardShown = false
    private let hiddenInput = UIView(frame: .zero)
    private var scrollLast: CGPoint = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        isAccessibilityElement = true
        accessibilityLabel = "Mac screen"
        accessibilityTraits = .allowsDirectInteraction
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover(_:))))
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.allowedTouchTypes = []
        addGestureRecognizer(scroll)
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Position réelle du pointeur du Mac : l'estimation du mode trackpad la reprend au repos,
    /// et la vue zoomée la suit.
    func remoteCursor(_ p: CGPoint) {
        guard machine.mode == .trackpad,
            machine.remoteCursor(p, at: ProcessInfo.processInfo.systemUptime)
        else { return }
        onLocal(.cursor(machine.cursor))
    }

    func setMode(_ m: DesktopTouchMachine.Mode) {
        guard m != machine.mode else { return }
        fingers.removeAll()
        dispatch(machine.setMode(m))
        scheduleTick()
    }

    func setKeyboardShown(_ shown: Bool) {
        guard shown != keyboardShown else { return }
        keyboardShown = shown
        reloadInputViews()
        if !isFirstResponder { _ = becomeFirstResponder() }
    }

    func cancelAll() {
        tickTask?.cancel()
        fingers.removeAll()
        dispatch(machine.cancel())
    }

    // MARK: Répondeur et clavier logiciel

    override var canBecomeFirstResponder: Bool { true }
    override var inputView: UIView? { keyboardShown ? nil : hiddenInput }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { DispatchQueue.main.async { [weak self] in _ = self?.becomeFirstResponder() } }
    }

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardType: UIKeyboardType = .default
    var returnKeyType: UIReturnKeyType = .default
    var inlinePredictionType: UITextInlinePredictionType = .no

    var hasText: Bool { true }

    func insertText(_ text: String) {
        guard let stream else { return }
        if text == "\n" { return tapKey(DesktopKeyMap.Mac.returnKey, extra: []) }
        if !sticky.isEmpty, text.count == 1, let c = text.first, let k = DesktopKeyMap.keyForCharacter(c) {
            return tapKey(k.code, extra: k.shift ? [.shift] : [])
        }
        stream.send(.text(text))
    }

    func deleteBackward() { tapKey(DesktopKeyMap.Mac.delete, extra: []) }

    /// Touche du clavier logiciel : avec les modificateurs collants, qui retombent ensuite.
    private func tapKey(_ code: UInt16, extra: Set<DesktopModifier>) {
        let mods = sticky.union(extra)
        stream?.send([.key(code: code, down: true, mods: mods), .key(code: code, down: false, mods: mods)])
        if !sticky.isEmpty { sticky = []; onStickyUsed() }
    }

    // MARK: Clavier matériel

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses {
            if let key = p.key, let c = DesktopKeyMap.command(hidUsage: key.keyCode.rawValue, uiKeyFlags: key.modifierFlags.rawValue, down: true) {
                stream?.send(c)
            } else {
                rest.insert(p)
            }
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        releaseKeys(presses, event: event, cancelled: false)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        releaseKeys(presses, event: event, cancelled: true)
    }

    private func releaseKeys(_ presses: Set<UIPress>, event: UIPressesEvent?, cancelled: Bool) {
        var rest = Set<UIPress>()
        for p in presses {
            if let key = p.key, let c = DesktopKeyMap.command(hidUsage: key.keyCode.rawValue, uiKeyFlags: key.modifierFlags.rawValue, down: false) {
                stream?.send(c)
            } else {
                rest.insert(p)
            }
        }
        guard !rest.isEmpty else { return }
        if cancelled { super.pressesCancelled(rest, with: event) } else { super.pressesEnded(rest, with: event) }
    }

    // MARK: Doigts

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            if t.type == .indirectPointer {
                pointerTouch = t
                pointerButton = event?.buttonMask.contains(.secondary) == true ? .right : .left
                let n = viewport.normalize(t.location(in: self))
                machine.pointerPlaced(at: n)
                stream?.send([.pointer(phase: .move, x: n.x, y: n.y, button: pointerButton, clicks: nil),
                              .pointer(phase: .down, x: n.x, y: n.y, button: pointerButton, clicks: t.tapCount > 0 ? min(t.tapCount, 3) : 1)])
            } else {
                fingers.append(t)
            }
        }
        feed()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let p = pointerTouch, touches.contains(p) {
            let n = viewport.normalize(p.location(in: self))
            machine.pointerPlaced(at: n)
            stream?.send(.pointer(phase: .move, x: n.x, y: n.y, button: pointerButton, clicks: nil))
        }
        if touches.contains(where: { fingers.contains($0) }) { feed() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches) }

    private func lift(_ touches: Set<UITouch>) {
        if let p = pointerTouch, touches.contains(p) {
            let n = viewport.normalize(p.location(in: self))
            stream?.send(.pointer(phase: .up, x: n.x, y: n.y, button: pointerButton, clicks: p.tapCount > 0 ? min(p.tapCount, 3) : 1))
            pointerTouch = nil
        }
        fingers.removeAll { touches.contains($0) }
        feed()
    }

    private func feed() {
        let pts = fingers.map { $0.location(in: self) }
        dispatch(machine.touches(pts, at: ProcessInfo.processInfo.systemUptime))
        scheduleTick()
    }

    private func scheduleTick() {
        tickTask?.cancel()
        guard let deadline = machine.deadline else { return }
        let wait = max(0, deadline - ProcessInfo.processInfo.systemUptime) + 0.005
        tickTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled else { return }
            self.dispatch(self.machine.tick(at: ProcessInfo.processInfo.systemUptime))
            self.scheduleTick()
        }
    }

    private func dispatch(_ outs: [DesktopTouchMachine.Output]) {
        for o in outs {
            if case .send(let c) = o { stream?.send(c) } else { onLocal(o) }
        }
    }

    // MARK: Trackpad et souris de l'iPad

    @objc private func hover(_ g: UIHoverGestureRecognizer) {
        guard g.state == .began || g.state == .changed, pointerTouch == nil else { return }
        let n = viewport.normalize(g.location(in: self))
        machine.pointerPlaced(at: n)
        stream?.send(.pointer(phase: .move, x: n.x, y: n.y, button: .left, clicks: nil))
    }

    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        switch g.state {
        case .began:
            scrollLast = t
            stream?.send(.scroll(dx: 0, dy: 0, phase: .began))
        case .changed:
            let dx = t.x - scrollLast.x, dy = t.y - scrollLast.y
            scrollLast = t
            if dx != 0 || dy != 0 { stream?.send(.scroll(dx: dx, dy: dy, phase: .changed)) }
        case .ended, .cancelled, .failed:
            stream?.send(.scroll(dx: 0, dy: 0, phase: .ended))
        default:
            break
        }
    }
}
#endif

/// Attente de la réponse du Mac : nom du Mac, anneau qui se vide jusqu'à l'expiration, rappel
/// de regarder la notification sur le Mac, et « Cancel » (la demande se retire du Mac aussi).
struct DesktopApprovalWaitCard: View {
    let wait: DesktopWaitInfo?
    let deadline: Date?
    let onCancel: () -> Void

    private var mac: String {
        let m = wait?.mac.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return m.isEmpty ? "your Mac" : m
    }

    private var total: TimeInterval { TimeInterval(max(wait?.timeoutMs ?? 0, 1)) / 1000 }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let left = deadline.map { max(0, $0.timeIntervalSince(ctx.date)) }
            VStack(spacing: 14) {
                ring(left)
                VStack(spacing: 6) {
                    Text("Waiting for \(mac)")
                        .font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    Text(wait?.known == false
                         ? "Allow this device on the Mac. Choose Always allow to skip this step next time."
                         : "Allow this session on the Mac to start.")
                        .font(.system(size: 14)).foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center).frame(maxWidth: 290)
                }
                Label("Check the notification on your Mac", systemImage: "bell.badge")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.white.opacity(0.1), in: Capsule())
                Button("Cancel", role: .cancel) { onCancel() }
                    .buttonStyle(.bordered)
                    .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: 360)
            .fondationGlass(RoundedRectangle(cornerRadius: 26, style: .continuous),
                            fallback: Color.black.opacity(0.55), border: .white.opacity(0.12))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Waiting for \(mac) to allow this device\(left.map { ", \(Self.clock($0)) left" } ?? "")")
        }
    }

    @ViewBuilder
    private func ring(_ left: TimeInterval?) -> some View {
        ZStack {
            Circle().stroke(.white.opacity(0.14), lineWidth: 4)
            if let left {
                Circle()
                    .trim(from: 0, to: CGFloat(min(1, left / total)))
                    .stroke(.white.opacity(0.9), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 1), value: left)
                Text(Self.clock(left))
                    .font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(.white)
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(width: 68, height: 68)
        .accessibilityHidden(true)
    }

    /// « 1:42 ».
    static func clock(_ t: TimeInterval) -> String {
        let s = Int(t.rounded(.up))
        return "\(s / 60):" + String(format: "%02d", s % 60)
    }
}
