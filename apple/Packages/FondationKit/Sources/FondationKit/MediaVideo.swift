import AVKit
import Observation
import SwiftUI

// The video of a conversation (#29): it plays in its card on a tap, with the controls of the system
// and their full screen button. One video at a time in the whole app; it pauses the sound that plays.

@MainActor @Observable
final class MediaVideoStage {
    static let shared = MediaVideoStage()

    /// The video in place of its still picture.
    private(set) var session: MediaVideoSession?
    /// Where each video was left, for as long as the app runs.
    private var left: [String: Double] = [:]
    @ObservationIgnored fileprivate let arbiter: AudioSessionArbiter
    @ObservationIgnored private var tokens: [any NSObjectProtocol] = []

    init(arbiter: AudioSessionArbiter = .shared) {
        self.arbiter = arbiter
        tokens = [
            NotificationCenter.default.addObserver(forName: AudioSessionArbiter.dictationBegan, object: arbiter, queue: .main) { @Sendable [weak self] _ in
                MainActor.assumeIsolated { self?.pause() }
            },
            MediaPlayback.whenAnotherPlays { [weak self] in self?.session?.engine.player } pause: { [weak self] in self?.pause() },
        ]
    }

    var active: Bool { session?.active ?? false }
    func session(_ card: String) -> MediaVideoSession? { session?.card == card ? session : nil }
    func position(of f: MediaFile) -> Double { left[f.id] ?? 0 }

    func play(_ file: MediaFile, card: String, at start: Double? = nil) {
        guard !MediaPlayback.refused(arbiter) else { return }
        VoiceController.active?.pause()
        MediaAudioPlayer.shared.pause()
        if let session, session.card == card, session.file.place == file.place {
            if let start { session.engine.seek(to: start) }
            return session.play()
        }
        stop()
        let new = MediaVideoSession(file: file, card: card, from: start ?? position(of: file), stage: self)
        session = new
        new.play()
    }

    func pause() { session?.engine.pause() }

    #if os(macOS)
    /// From the actions of the card. The system leaves its own full screen button out of a narrow film.
    func playFullScreen(_ file: MediaFile, card: String) async {
        if session(card)?.active != true { play(file, card: card) }
        // Its card takes the player at the next pass, and an empty screen shows nothing.
        for _ in 0..<100 {
            guard let session = session(card), session.failure == nil else { return }
            if session.mounted, session.ready { return session.fillScreen() }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
    #endif

    func stop() {
        guard let old = session else { return }
        left[old.file.id] = old.finished || old.engine.position <= 0 ? nil : old.engine.position
        session = nil
        old.close()
        MediaPlayback.rest()
    }

    /// The card left the screen, or was built again: the video stops unless it fills the screen or its
    /// card is back at once.
    func leave(_ old: MediaVideoSession) {
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            if session === old, !old.mounted, !old.fullScreen { stop() }
        }
    }
}

/// One video being played, with the system player that shows it.
@MainActor @Observable
final class MediaVideoSession: NSObject {
    let file: MediaFile
    let card: String
    private(set) var phase = MediaEngine.State.paused
    /// Its first picture is on screen: the still one can leave.
    private(set) var ready = false
    @ObservationIgnored let engine: MediaEngine
    @ObservationIgnored private(set) weak var stage: MediaVideoStage?
    @ObservationIgnored fileprivate(set) var fullScreen = false
    @ObservationIgnored private(set) var finished = false
    /// The file was opened again once since it last played.
    @ObservationIgnored private var renewed = false
    @ObservationIgnored private var watch: NSKeyValueObservation?

    #if os(iOS)
    @ObservationIgnored let screen = AVPlayerViewController()
    var mounted: Bool { screen.viewIfLoaded?.window != nil }
    #else
    @ObservationIgnored let screen = AVPlayerView()
    /// While the film fills the screen from the actions of its card: what brings it back.
    @ObservationIgnored fileprivate var waysBack: (key: Any?, away: (any NSObjectProtocol)?)?
    var mounted: Bool { screen.window != nil }
    #endif

    init(file: MediaFile, card: String, from start: Double, stage: MediaVideoStage) {
        self.file = file
        self.card = card
        self.stage = stage
        engine = MediaEngine(file, at: start)
        super.init()
        // Another screen would have to read the file by itself, and it cannot.
        engine.player.allowsExternalPlayback = false
        engine.onChange = { [weak self] in self?.follow() }
        engine.onOutsideStart = { [weak self] in self?.startedOutside() }
        screen.player = engine.player
        screen.updatesNowPlayingInfoCenter = false
        screen.allowsPictureInPicturePlayback = false
        screen.delegate = self
        #if os(iOS)
        screen.videoGravity = .resizeAspect
        screen.exitsFullScreenWhenPlaybackEnds = true
        #else
        screen.controlsStyle = .inline
        screen.showsFullScreenToggleButton = true
        #endif
        watch = screen.observe(\.isReadyForDisplay, options: .initial) { @Sendable [weak self] _, _ in
            Task { @MainActor in if let self, !self.ready, self.screen.isReadyForDisplay { self.ready = true } }
        }
    }

    var active: Bool { phase == .playing || phase == .loading }
    var failure: MediaFileError? { if case .failed(let why) = phase { why } else { nil } }
    /// Given up by the system during a pause: it would not play again from its own controls.
    private var lost: Bool { phase == .paused && engine.gaveUp }

    func play() {
        finished = false
        engine.prepare()
        start()
    }

    /// The controls of the system play it: the rules of a tap on the card apply too.
    private func startedOutside() {
        guard let stage, !MediaPlayback.refused(stage.arbiter) else { return engine.pause() }
        VoiceController.active?.pause()
        finished = false
        start()
    }

    private func start() {
        Task { await MediaPlayback.start(engine) { await MediaAudioSession.begin(video: true, silent: $0) } }
    }

    func close() {
        #if os(macOS)
        leaveScreen()
        #endif
        watch = nil
        engine.close()
        screen.player = nil
    }

    private func follow() {
        if phase != engine.state {
            phase = engine.state
            switch phase {
            case .ended:
                finished = true
                #if os(macOS)
                leaveScreen()
                #endif
                if !fullScreen { stage?.stop() }
            case .playing: (finished, renewed) = (false, false)
            case .failed: MediaPlayback.rest()
            case .loading, .paused: break
            }
        }
        if phase == .playing, !fullScreen, scrolledAway { engine.pause() }
        guard lost else { return }
        // The still picture comes back, and the next tap opens the file again where it was.
        guard fullScreen else {
            stage?.stop()
            return
        }
        guard !renewed else { return }
        renewed = true
        engine.renew()
    }

    /// The row can stay alive far out of the screen.
    private var scrolledAway: Bool {
        #if os(iOS)
        guard let view = screen.viewIfLoaded, let window = view.window else { return false }
        return !window.bounds.intersects(view.convert(view.bounds, to: nil))
        #else
        return screen.window != nil && screen.visibleRect.isEmpty
        #endif
    }

    fileprivate func leftFullScreen(playing: Bool) {
        fullScreen = false
        if finished || lost { stage?.stop() } else if playing { engine.player.play() }
        // The row may be gone since.
        if !mounted { stage?.leave(self) }
    }
}

#if os(iOS)
extension MediaVideoSession: @preconcurrency AVPlayerViewControllerDelegate {
    func playerViewController(_ c: AVPlayerViewController, willBeginFullScreenPresentationWithAnimationCoordinator t: any UIViewControllerTransitionCoordinator) {
        fullScreen = true
        t.animate(alongsideTransition: nil) { [weak self] context in
            let cancelled = context.isCancelled
            MainActor.assumeIsolated { if cancelled { self?.fullScreen = false } }
        }
    }

    func playerViewController(_ c: AVPlayerViewController, willEndFullScreenPresentationWithAnimationCoordinator t: any UIViewControllerTransitionCoordinator) {
        // The system pauses on the way back.
        let playing = engine.player.timeControlStatus != .paused
        t.animate(alongsideTransition: nil) { [weak self] context in
            let cancelled = context.isCancelled
            MainActor.assumeIsolated { if !cancelled { self?.leftFullScreen(playing: playing) } }
        }
    }
}

/// A row of the conversation shows views only (`UIHostingConfiguration`), and the system player is a view
/// controller: it joins the controller of the page, and its view goes into the card.
struct MediaVideoSurface: UIViewRepresentable {
    let session: MediaVideoSession

    func makeUIView(context: Context) -> Holder { Holder(session) }
    func updateUIView(_ v: Holder, context: Context) { v.take() }
    static func dismantleUIView(_ v: Holder, coordinator: ()) { v.leave() }

    /// The player moves from the old view of its card to the new one when the row is built again.
    final class Holder: UIView {
        private let session: MediaVideoSession
        private var here: Bool { session.screen.viewIfLoaded?.superview === self }

        init(_ session: MediaVideoSession) {
            self.session = session
            super.init(frame: .zero)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { nil }

        func take() {
            // A row that is only measured has no window: the player stays where it is seen.
            guard window != nil, !here, !session.fullScreen, let page else { return }
            let screen = session.screen
            Self.free(screen)
            page.addChild(screen)
            screen.view.frame = bounds
            screen.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(screen.view)
            screen.didMove(toParent: page)
        }

        func leave() {
            if here, !session.fullScreen { Self.free(session.screen) }
            session.stage?.leave(session)
        }

        private static func free(_ screen: UIViewController) {
            screen.willMove(toParent: nil)
            screen.viewIfLoaded?.removeFromSuperview()
            screen.removeFromParent()
        }

        private var page: UIViewController? {
            var responder: UIResponder? = next
            while let now = responder {
                if let page = now as? UIViewController { return page }
                responder = now.next
            }
            return nil
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { leave() } else { take() }
        }
    }
}
#else
extension MediaVideoSession: @preconcurrency AVPlayerViewDelegate {
    func playerViewWillEnterFullScreen(_ v: AVPlayerView) { fullScreen = true }
    func playerViewDidExitFullScreen(_ v: AVPlayerView) { leftFullScreen(playing: false) }

    /// Escape, another app or the end of the film brings it back to its card.
    func fillScreen() {
        guard !fullScreen, let display = screen.window?.screen else { return }
        fullScreen = true
        screen.showsFullScreenToggleButton = false
        guard screen.enterFullScreenMode(display, withOptions: [.fullScreenModeAllScreens: false]) else {
            screen.showsFullScreenToggleButton = true
            fullScreen = false
            return
        }
        screen.window?.makeFirstResponder(screen)
        waysBack = (
            NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53 else { return event }
                MainActor.assumeIsolated { self?.leaveScreen() }
                return nil
            },
            NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { @Sendable [weak self] _ in
                MainActor.assumeIsolated { self?.leaveScreen() }
            }
        )
    }

    fileprivate func leaveScreen() {
        guard let back = waysBack else { return }
        waysBack = nil
        if let key = back.key { NSEvent.removeMonitor(key) }
        if let away = back.away { NotificationCenter.default.removeObserver(away) }
        screen.exitFullScreenMode(options: nil)
        screen.showsFullScreenToggleButton = true
        leftFullScreen(playing: false)
    }
}

struct MediaVideoSurface: NSViewRepresentable {
    let session: MediaVideoSession

    func makeNSView(context: Context) -> Holder { Holder(session) }
    func updateNSView(_ v: Holder, context: Context) { v.take() }
    static func dismantleNSView(_ v: Holder, coordinator: ()) { v.leave() }

    final class Holder: NSView {
        private let session: MediaVideoSession

        init(_ session: MediaVideoSession) {
            self.session = session
            super.init(frame: .zero)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { nil }

        func take() {
            guard session.screen.superview !== self, !session.fullScreen else { return }
            session.screen.removeFromSuperview()
            session.screen.frame = bounds
            session.screen.autoresizingMask = [.width, .height]
            addSubview(session.screen)
        }

        func leave() { session.stage?.leave(session) }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { leave() }
        }
    }
}
#endif
