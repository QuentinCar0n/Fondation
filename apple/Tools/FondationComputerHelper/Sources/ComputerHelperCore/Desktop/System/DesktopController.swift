import CoreGraphics
import Foundation
import Synchronization
import os

/// The Mac side windows of the remote desktop, implemented by the helper app: the consent
/// panel and the menu bar indicator (spec 2026-12-16 section 7).
@MainActor
public protocol DesktopUI: AnyObject {
    /// Shows "<device> wants to control this Mac" with Allow once, Always allow (when
    /// `canAlways`) and Deny, without activating the helper. `answer` runs once, `.timeout` when
    /// nobody answered in `timeout`.
    func askConsent(
        session: String, device: String, timeout: Duration, canAlways: Bool,
        answer: @escaping @MainActor (DesktopConsentAnswer) -> Void)
    /// Closes the panel of `session` if it is still shown (the daemon left or timed out).
    func cancelConsent(session: String)
    /// Shows or hides the menu bar indicator. "Stop all" calls `DesktopController.stopAll()`.
    func showSessions(_ model: DesktopIndicatorModel)
}

/// Runs the remote desktop behind `DesktopServer` (spec 2026-12-16 sections 5.1 and 7): the
/// hello event, capture and encoding on `start`, rate changes, keyframes, input injection,
/// the clipboard, consent and the indicator, and the locked screen.
///
/// Threads: control state lives on `queue` (serial). Input commands go straight from the
/// connection's reader thread to `inputQueue` (serial, in order) through `gate`, so a slow
/// control step (a capture restart) never delays the pointer. Capture starts and stops run one
/// after the other in a task chain (`captureOps`), each checking `generation` so a start that
/// a later stop overtook never runs.
///
/// The controller lives as long as the app, so its closures hold it strongly.
///
/// `@unchecked Sendable` justification: every mutable stored property is confined to `queue`
/// (control state), `inputQueue` (`injector`) or the main actor (`main`), or behind a `Mutex`.
public final class DesktopController: @unchecked Sendable {
    private let queue = DispatchQueue(label: "fondation.desktop.control", qos: .userInitiated)
    private let inputQueue = DispatchQueue(label: "fondation.desktop.input", qos: .userInteractive)
    private let capture = DesktopCapture()
    private let consents = DesktopConsentBook()
    private let main: DesktopMainState
    private let log = Logger(subsystem: "com.ultra.fondation.computer-helper", category: "desktop")

    // Confined to `queue`.
    private var connection: DesktopConnection?
    private var wanted: Wanted?
    private var pipeline: Pipeline?
    private var locked = false
    private var stream = DesktopStreamState()
    private var lastHello: DesktopEvent?
    private var lockMonitor: LockMonitor?
    private var captureOps: Task<Void, Never>?
    /// Cursor position poll while capturing (kind 4), and the last payload sent.
    private var cursorTimer: DispatchSourceTimer?
    private var lastCursor: Data?

    // Confined to `inputQueue`.
    private let injector: DesktopInjector

    private let generation = Atomic<UInt64>(0)
    private let gate = Mutex<InputGate>(InputGate())

    /// What `start` asked for, kept while locked so capture resumes on unlock.
    struct Wanted {
        var display: UInt32?
        var settings: DesktopStreamSettings
        var codec: DesktopCodec
    }

    struct Pipeline {
        var encoder: DesktopEncoder
        var target: DesktopCapture.Target
        var scale: Double
    }

    /// Whether input may be posted now, and where.
    struct InputGate {
        var enabled = false
        var display: CGRect = .zero
        var accessibility = false
        var connectionId: UInt64 = 0
        var lastPermissionError: TimeInterval = 0
    }

    /// Between two `permission_missing` errors for input, at least this long.
    static let permissionErrorInterval: TimeInterval = 5
    /// Permissions and displays are checked this often; a change sends hello again.
    static let monitorInterval: Duration = .seconds(2)
    /// Cursor position poll: 15 Hz, sent only on change, so a still cursor costs nothing.
    static let cursorInterval: DispatchTimeInterval = .milliseconds(66)

    @MainActor
    public init() {
        main = DesktopMainState()
        injector = DesktopInjector()
    }

    @MainActor
    public func attach(ui: DesktopUI) {
        main.ui = ui
    }

    /// The server callbacks.
    public var handlers: DesktopServer.Handlers {
        DesktopServer.Handlers(
            connected: { [self] connection in queue.async { self.connected(connection) } },
            received: { [self] command, connection in received(command, from: connection) },
            disconnected: { [self] connection in queue.async { self.disconnected(connection) } })
    }

    /// "Stop all" on the Mac: capture stops now, input is released and ignored until the next
    /// `start`, the indicator hides, and the daemon is told (`stop_requested`) so it ends every
    /// session.
    public func stopAll() {
        queue.async { [self] in
            log.info("desktop_stop_all")
            connection?.send(DesktopEvent.stopRequested.packet())
            wanted = nil
            stopPipeline()
            sendState()
        }
        onMain { main in main.ui?.showSessions(DesktopIndicatorModel(sessions: [])) }
    }

    /// App quit: everything stops.
    public func shutdown() {
        queue.sync {
            connection?.close()
            resetSession()
        }
    }

    // MARK: Connection life

    private func connected(_ conn: DesktopConnection) {
        resetSession()
        connection = conn
        gate.withLock { $0.connectionId = conn.id }
        log.info("desktop_connected")
        let monitor = LockMonitor { [self] isLocked in
            self.queue.async { self.lockChanged(isLocked) }
        }
        lockMonitor = monitor
        monitor.start()
        // After the reset's main actor step (`onMain` keeps the order).
        onMain { [self] main in
            main.monitor?.cancel()
            main.monitor = Task { @MainActor in
                while !Task.isCancelled {
                    let hello = DesktopEvent.hello(
                        permissions: DesktopDisplays.permissions(), displays: DesktopDisplays.current())
                    self.queue.async { self.helloChanged(hello, for: conn) }
                    try? await Task.sleep(for: Self.monitorInterval)
                }
            }
        }
    }

    private func disconnected(_ conn: DesktopConnection) {
        guard connection === conn else { return }
        log.info("desktop_disconnected")
        resetSession()
    }

    /// Back to no session: capture stopped, input released, consents dropped, indicator and
    /// clipboard off, monitors stopped. On `queue`.
    private func resetSession() {
        connection = nil
        wanted = nil
        lastHello = nil
        stopPipeline()
        stream = DesktopStreamState()
        lockMonitor?.stop()
        lockMonitor = nil
        gate.withLock { $0 = InputGate() }
        let pending = consents.drain()
        onMain { main in
            main.monitor?.cancel()
            main.monitor = nil
            for session in pending { main.ui?.cancelConsent(session: session) }
            main.ui?.showSessions(DesktopIndicatorModel(sessions: []))
            main.clipboard?.stop()
        }
    }

    private func helloChanged(_ hello: DesktopEvent, for conn: DesktopConnection) {
        guard connection === conn else { return }
        if case .hello(let permissions, _) = hello {
            gate.withLock { $0.accessibility = permissions.accessibility }
        }
        guard hello != lastHello else { return }
        lastHello = hello
        conn.send(hello.packet())
    }

    // MARK: Commands

    /// On the reader thread: input goes to `inputQueue`, the rest to `queue`.
    private func received(_ command: DesktopCommand, from conn: DesktopConnection) {
        if command.isInput {
            postInput(command, from: conn)
            return
        }
        queue.async { [self] in
            guard connection === conn else { return }
            handle(command, conn)
        }
    }

    private func handle(_ command: DesktopCommand, _ conn: DesktopConnection) {
        switch command {
        case .start(let display, let settings, let codec):
            wanted = Wanted(display: display, settings: settings, codec: codec)
            startPipeline()
        case .rate(let fps, let bitrate, let scale):
            guard var w = wanted else { return }
            let old = w.settings
            w.settings = DesktopStreamSettings(
                fps: fps ?? old.fps, bitrate: bitrate ?? old.bitrate, scale: scale ?? old.scale)
            wanted = w
            guard let pipeline else { return }
            if w.settings.scale != pipeline.scale {
                startPipeline()
            } else {
                pipeline.encoder.setRate(fps: w.settings.fps, bitrate: w.settings.bitrate)
                if w.settings.fps != old.fps {
                    let fps = w.settings.fps
                    chainCapture { capture, _ in await capture.setFrameRate(fps) }
                }
            }
        case .keyframe:
            requestKeyframe()
        case .stop:
            wanted = nil
            stopPipeline()
            sendState()
        case .consent(let session, let device, let timeoutMs, let canAlways):
            askConsent(
                session: session, device: device, timeoutMs: timeoutMs, canAlways: canAlways, conn: conn)
        case .consentCancel(let session):
            // Answered in the Mac app, or the device gave up: no answer to send back.
            if consents.resolve(session) {
                log.info("desktop_consent_cancelled")
                onMain { main in main.ui?.cancelConsent(session: session) }
            }
        case .sessions(let active):
            let model = DesktopIndicatorModel(sessions: active)
            onMain { [self] main in
                main.ui?.showSessions(model)
                if model.visible {
                    main.clipboard(send: sendClipboard).start()
                } else {
                    main.clipboard?.stop()
                }
            }
        case .clipboard(let text):
            onMain { [self] main in
                main.clipboard(send: sendClipboard).set(text)
            }
        case .hello, .unknown, .pointer, .pointerDelta, .scroll, .key, .text, .gesture:
            break
        }
    }

    /// Mac clipboard text to the daemon (kind 5).
    private var sendClipboard: @Sendable (String) -> Void {
        { [self] text in
            queue.async { self.connection?.send(DesktopPackets.frame(.clipboard, Data(text.utf8))) }
        }
    }

    private func postInput(_ command: DesktopCommand, from conn: DesktopConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        let decision = gate.withLock { g -> (post: Bool, display: CGRect, reportMissing: Bool) in
            guard g.enabled, g.connectionId == conn.id else { return (false, .zero, false) }
            if !g.accessibility {
                let report = now - g.lastPermissionError >= Self.permissionErrorInterval
                if report { g.lastPermissionError = now }
                return (false, .zero, report)
            }
            return (true, g.display, false)
        }
        if decision.reportMissing {
            conn.send(
                DesktopEvent.error(code: .permissionMissing, message: "accessibility permission missing")
                    .packet())
        }
        guard decision.post else { return }
        let display = decision.display
        inputQueue.async { [injector] in injector.apply(command, display: display) }
    }

    // MARK: Capture pipeline

    /// (Re)starts capture and encoding for `wanted`. On `queue`.
    private func startPipeline() {
        guard let wanted, let conn = connection else { return }
        stopPipeline()
        guard !locked else {
            sendState()
            return
        }
        guard Permissions.screenRecording else {
            conn.send(
                DesktopEvent.error(code: .permissionMissing, message: "screen recording permission missing")
                    .packet())
            sendState()
            return
        }
        guard let target = DesktopCapture.target(display: wanted.display) else {
            conn.send(DesktopEvent.error(code: .captureFailed, message: "display not found").packet())
            sendState()
            return
        }
        let size = DesktopGeometry.captureSize(
            points: target.bounds.size, pixelScale: target.pixelScale, scale: wanted.settings.scale,
            maxDimension: DesktopGeometry.maxDimension(for: wanted.codec))
        let encoder: DesktopEncoder
        do {
            encoder = try DesktopEncoder(
                preferred: wanted.codec, width: size.width, height: size.height,
                fps: wanted.settings.fps, bitrate: wanted.settings.bitrate,
                onFormat: { format in conn.send(DesktopPackets.frame(.format, format)) },
                onFrame: { keyframe, captureUs, nals in
                    conn.send(
                        DesktopPackets.frame(
                            .frame,
                            DesktopPackets.framePayload(keyframe: keyframe, captureUs: captureUs, nals: nals)),
                        frame: true, keyframe: keyframe)
                })
        } catch {
            log.error("desktop_encoder_failed")
            conn.send(DesktopEvent.error(code: .encoderFailed, message: "no video encoder").packet())
            sendState()
            return
        }
        conn.send(
            DesktopPackets.frame(
                .log, Data("encoder \(encoder.codec.name) \(encoder.width)x\(encoder.height)".utf8)))
        pipeline = Pipeline(encoder: encoder, target: target, scale: wanted.settings.scale)
        let gen = generation.add(1, ordering: .sequentiallyConsistent).newValue
        let fps = wanted.settings.fps
        chainCapture { [self] capture, current in
            guard current() == gen else { return }
            do {
                try await capture.start(
                    target: target, width: encoder.width, height: encoder.height, fps: fps,
                    onFrame: { buffer, captureUs in
                        if conn.needsKeyframe { encoder.forceKeyframe() }
                        encoder.encode(buffer, captureUs: captureUs)
                    },
                    onStopped: { _ in self.queue.async { self.captureLost(gen) } })
                // A stop or restart came in while starting: this stream is not wanted.
                if current() != gen {
                    await capture.stop()
                    return
                }
                self.queue.async { self.captureStarted(gen) }
            } catch {
                self.queue.async { self.captureFailed(gen) }
            }
        }
    }

    private func captureStarted(_ gen: UInt64) {
        guard gen == generation.load(ordering: .sequentiallyConsistent), let pipeline else { return }
        let display = pipeline.target.bounds
        gate.withLock { g in
            g.enabled = true
            g.display = display
            g.accessibility = Permissions.accessibility
        }
        stream.capturing = true
        stream.display = pipeline.target.id
        sendState()
        startCursor(display: display)
    }

    /// Sends the cursor position over `display` when it changes, until `stopCursor`. On `queue`.
    private func startCursor(display: CGRect) {
        stopCursor()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: Self.cursorInterval)
        timer.setEventHandler { [self] in
            guard let location = CGEvent(source: nil)?.location,
                let payload = DesktopPackets.cursorPayload(location: location, display: display),
                payload != lastCursor
            else { return }
            lastCursor = payload
            connection?.send(DesktopPackets.frame(.cursor, payload))
        }
        cursorTimer = timer
        timer.resume()
    }

    private func stopCursor() {
        cursorTimer?.cancel()
        cursorTimer = nil
        lastCursor = nil
    }

    private func captureFailed(_ gen: UInt64) {
        guard gen == generation.load(ordering: .sequentiallyConsistent) else { return }
        log.error("desktop_capture_failed")
        stopPipeline()
        let message = Permissions.screenRecording ? "screen capture failed" : "screen recording permission missing"
        let code: DesktopErrorCode = Permissions.screenRecording ? .captureFailed : .permissionMissing
        connection?.send(DesktopEvent.error(code: code, message: message).packet())
        sendState()
    }

    /// The stream stopped on its own (display gone, permission revoked).
    private func captureLost(_ gen: UInt64) {
        captureFailed(gen)
    }

    /// Stops capture and encoding; `wanted` is kept. On `queue`.
    private func stopPipeline() {
        generation.add(1, ordering: .sequentiallyConsistent)
        let hadPipeline = pipeline != nil
        pipeline?.encoder.invalidate()
        pipeline = nil
        stream.capturing = false
        stopCursor()
        let wasEnabled = gate.withLock { g -> Bool in
            defer { g.enabled = false }
            return g.enabled
        }
        if wasEnabled {
            inputQueue.async { [injector] in injector.releaseAll() }
        }
        if hadPipeline {
            chainCapture { capture, _ in await capture.stop() }
        }
    }

    /// Runs `op` after every capture operation queued before it. `op` gets the capture and a
    /// reader of the current generation. On `queue`.
    private func chainCapture(
        _ op: @escaping @Sendable (DesktopCapture, @Sendable () -> UInt64) async -> Void
    ) {
        let previous = captureOps
        captureOps = Task { [self] in
            await previous?.value
            await op(capture) { self.generation.load(ordering: .sequentiallyConsistent) }
        }
    }

    private func requestKeyframe() {
        guard let encoder = pipeline?.encoder else { return }
        let before = encoder.encodedFrames
        encoder.forceKeyframe()
        // A still screen sends no new frame: encode the last one again.
        let capture = self.capture
        queue.asyncAfter(deadline: .now() + .milliseconds(80)) { [self] in
            guard self.pipeline?.encoder === encoder, encoder.encodedFrames == before else {
                return
            }
            capture.repeatLastFrame()
        }
    }

    private func lockChanged(_ isLocked: Bool) {
        guard locked != isLocked || stream.locked != isLocked else { return }
        locked = isLocked
        stream.locked = isLocked
        if isLocked {
            log.info("desktop_locked")
            if pipeline != nil { stopPipeline() }
            sendState()
        } else {
            log.info("desktop_unlocked")
            if wanted != nil { startPipeline() } else { sendState() }
        }
    }

    private func sendState() {
        connection?.send(stream.event.packet())
    }

    // MARK: Consent

    private func askConsent(
        session: String, device: String, timeoutMs: Int, canAlways: Bool, conn: DesktopConnection
    ) {
        guard consents.begin(session) else { return }
        let consents = self.consents
        // Resolves `session` once; true when this call did.
        let finish: @Sendable (DesktopConsentAnswer) -> Bool = { [self] answer in
            guard consents.resolve(session) else { return false }
            self.queue.async {
                guard self.connection === conn else { return }
                self.log.info("desktop_consent answer=\(answer.rawValue, privacy: .public)")
                conn.send(DesktopEvent.consent(session: session, answer: answer).packet())
            }
            return true
        }
        onMain { main in
            if let ui = main.ui {
                ui.askConsent(
                    session: session, device: device, timeout: .milliseconds(timeoutMs), canAlways: canAlways
                ) {
                    _ = finish($0)
                }
            } else {
                _ = finish(.deny)
            }
        }
        // Backstop: an answer always comes, even if the panel never answered.
        queue.asyncAfter(deadline: .now() + .milliseconds(timeoutMs + 1_000)) { [self] in
            guard finish(.timeout) else { return }
            onMain { main in main.ui?.cancelConsent(session: session) }
        }
    }

    /// Runs `body` on the main actor, in call order (the main queue is FIFO, unlike tasks).
    private func onMain(_ body: @escaping @Sendable @MainActor (DesktopMainState) -> Void) {
        let main = self.main
        DispatchQueue.main.async {
            MainActor.assumeIsolated { body(main) }
        }
    }
}

/// Main actor state of the controller: the UI and the clipboard poller.
@MainActor
final class DesktopMainState {
    weak var ui: DesktopUI?
    var clipboard: DesktopClipboard?
    var monitor: Task<Void, Never>?

    /// The clipboard poller, made on first use.
    func clipboard(send: @escaping @Sendable (String) -> Void) -> DesktopClipboard {
        if let clipboard { return clipboard }
        let made = DesktopClipboard { send($0) }
        clipboard = made
        return made
    }
}
