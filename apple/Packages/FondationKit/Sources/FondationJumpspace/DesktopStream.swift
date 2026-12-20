import AVFoundation
import CoreMedia
import Foundation
import QuartzCore
import VideoToolbox
import FondationKit

// Bureau à distance (spec 2026-12-16-remote-desktop-design.md, 5.2) : client WebSocket de
// `GET /api/desktop/stream`. Le démon relaie l'écran du Mac encodé par le helper (HEVC, repli
// H.264) ; l'app décode avec AVSampleBufferDisplayLayer. Les commandes d'entrée partent en JSON
// sur le même socket.
//
// Comme `DeviceVideoStream`, les images ne passent jamais par le thread principal : chaque paquet
// est mis en CMSampleBuffer dans le rappel de réception (file de URLSession) puis donné au
// renderer. Le thread principal ne voit que les changements d'état. Le socket passe par la
// session du store : jeton du démon local en en-tête, et tunnel Fondation Connect quand l'URL de
// base est celle du tunnel (127.0.0.1:<port>).
//
// À travers Fondation Connect, le flux prouve d'abord la présence du propriétaire (spec
// 2026-12-17-trusted-device-biometric-design.md) : Face ID ou Touch ID ici, `presence=` dans
// l'URL, et le Mac passe en direct sans clic. Face ID annulé : rien ne part vers le Mac, l'écran
// montre « Not connected » et « Try again ». Une reconnexion dans les 5 minutes ne redemande pas
// (le démon garde la preuve). En local ou sur le réseau avec le jeton : inchangé.

@MainActor
@Observable
public final class DesktopStream {
    /// Fin de session, avec le texte montré à l'utilisateur (spec 9).
    public enum EndReason: Equatable, Sendable {
        case disabled
        case unavailable
        case permissionMissing
        /// Refusé sur le Mac.
        case denied
        /// Personne n'a répondu sur le Mac à temps.
        case noAnswer
        /// Appareil retiré de la liste sur le Mac (ou tunnel sans appareil connu).
        case notAllowed
        case stopped
        /// Socket perdu, démon trop ancien ou injoignable.
        case connectionLost(String?)
        /// Face ID ou Touch ID annulé, ou indisponible : le flux n'a pas été ouvert.
        case notConnected(String)

        public var message: String {
            switch self {
            case .disabled: "Remote desktop is off on this Mac. Turn it on in Fondation Settings on the Mac."
            case .unavailable: "The Mac helper is not running."
            case .permissionMissing: "Fondation Computer Helper needs Screen Recording and Accessibility on the Mac."
            case .denied: "Your Mac declined the request."
            case .noAnswer: "No one answered on your Mac. Make sure someone is at the Mac, then ask again."
            case .notAllowed: "This device is no longer allowed to control your Mac. Ask again to send a new request."
            case .stopped: "Session ended on the Mac."
            case .connectionLost(let m): m ?? "Lost the connection to the Mac."
            case .notConnected(let m): m
            }
        }

        /// Fin qui vaut la peine de réessayer depuis le téléphone.
        /// Titre court de la carte de fin.
        public var title: String {
            switch self {
            case .disabled: "Remote desktop is off"
            case .unavailable: "Mac helper unavailable"
            case .permissionMissing: "Permissions needed on the Mac"
            case .denied: "Request declined"
            case .noAnswer: "No answer"
            case .notAllowed: "Not allowed anymore"
            case .stopped: "Session ended"
            case .connectionLost: "Connection lost"
            case .notConnected: "Not connected"
            }
        }

        /// Le bouton relance une demande d'accord (« Ask again ») plutôt qu'une connexion.
        public var asksAgain: Bool {
            switch self {
            case .denied, .noAnswer, .notAllowed: true
            default: false
            }
        }

        public var canRetry: Bool {
            switch self {
            case .unavailable, .connectionLost, .denied, .noAnswer, .notAllowed, .stopped, .notConnected: true
            case .disabled, .permissionMissing: false
            }
        }
    }

    public enum State: Equatable, Sendable {
        case connecting
        case waitingConsent
        case live
        /// Mac verrouillé : capture en pause, la session reprend au déverrouillage.
        case locked
        case ended(EndReason)
    }

    public private(set) var state: State = .connecting
    /// Écrans du Mac (message `hello`).
    public private(set) var displays: [DesktopDisplay] = []
    /// Écran capturé.
    public private(set) var display: UInt32?
    /// Taille de la vidéo en pixels.
    public private(set) var videoSize: CGSize?
    public private(set) var codec: DesktopCodec?
    /// Images affichées par seconde (mise à jour deux fois par seconde).
    public private(set) var fps: Double = 0
    /// Aller-retour ping/pong, en ms.
    public private(set) var rttMs: Int?
    /// Une image au moins a été affichée depuis la connexion.
    public private(set) var hasVideo = false
    /// Texte du presse-papiers du Mac (kind 5), proposé avec « Copy », jamais copié d'office.
    public var clipboardOffer: String?
    /// Message du démon joint au dernier état (diagnostic).
    public private(set) var serverMessage: String?
    /// Attente de la réponse du Mac : nom du Mac, durée, appareil déjà connu.
    public private(set) var wait: DesktopWaitInfo?
    /// Fin de la demande, horloge de cet appareil (`remaining_ms` à la réception).
    public private(set) var waitDeadline: Date?

    /// Position du pointeur du Mac (kind 4), jusqu'à 20 fois par seconde. Hors observation :
    /// seule la surface d'entrée s'en sert, la vue SwiftUI n'a pas à se redessiner.
    @ObservationIgnored public var onCursor: ((CGPoint) -> Void)?
    @ObservationIgnored public let layer: AVSampleBufferDisplayLayer
    @ObservationIgnored private let pipe: DesktopVideoPipe
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let base: URL
    @ObservationIgnored private let device: String
    @ObservationIgnored private var task: URLSessionWebSocketTask?
    @ObservationIgnored private var pingTask: Task<Void, Never>?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var reconnects = 0
    @ObservationIgnored private let prover: Prover?
    @ObservationIgnored private var proving: Task<Void, Never>?
    /// Dernière preuve acceptée par le flux : une reprise après une coupure, peu après, n'en
    /// redemande pas (le démon la garde 5 minutes ; 4 ici, pour l'écart d'horloge).
    @ObservationIgnored private var provenAt: Date?
    nonisolated static let proofReuse: TimeInterval = 240

    /// Preuve de présence : jeton `<challenge_id>.<signature>` (`PresenceClient.prove`).
    public typealias Prover = @Sendable () async throws -> String

    /// `device` : nom affiché sur le Mac (alerte de consentement, indicateur). `prover` : à
    /// travers Fondation Connect seulement, la preuve demandée avant d'ouvrir le flux.
    public init(session: URLSession, base: URL, device: String, prover: Prover? = nil) {
        self.session = session
        self.base = base
        self.device = device
        self.prover = prover
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.preventsDisplaySleepDuringVideoPlayback = true
        self.layer = layer
        pipe = DesktopVideoPipe(renderer: layer.sampleBufferRenderer)
    }

    /// URL du socket (pure, testée). Sans fps, débit ni échelle : le démon choisit selon le chemin
    /// (pleine qualité en local, réduite à travers le tunnel, spec 5.2).
    public nonisolated static func streamURL(base: URL, device: String, display: UInt32?, codec: DesktopCodec?,
                                             presence: String? = nil) -> URL? {
        guard var c = URLComponents(url: base.appendingPathComponent("api/desktop/stream"), resolvingAgainstBaseURL: false)
        else { return nil }
        c.scheme = base.scheme == "https" ? "wss" : "ws"
        var q = [URLQueryItem(name: "device", value: device)]
        if let display { q.append(.init(name: "display", value: String(display))) }
        if let codec { q.append(.init(name: "codec", value: codec == .hevc ? "hevc" : "h264")) }
        if let presence { q.append(.init(name: "presence", value: presence)) }
        c.queryItems = q
        return c.url
    }

    /// Codec demandé : HEVC quand l'appareil le décode en matériel, sinon H.264.
    public nonisolated static var preferredCodec: DesktopCodec {
        VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? .hevc : .h264
    }

    /// Le Mac du compte derrière `base`, quand c'est le port local d'un tunnel Fondation Connect
    /// (pur, testé). Une adresse du réseau ou le démon local : `nil`.
    public nonisolated static func connectHost<Host>(base: URL, lookup: (Int) -> Host?) -> Host? {
        guard LocalDaemonAuth.isLoopback(base), let port = base.port else { return nil }
        return lookup(port)
    }

    /// URL de la première connexion : avec la preuve de présence quand le flux en demande une.
    func connectURL() async throws -> URL? {
        let token = try await prover?()
        return Self.streamURL(base: base, device: device, display: display, codec: Self.preferredCodec, presence: token)
    }

    public func start() {
        start(reuseProof: false)
    }

    private func start(reuseProof: Bool) {
        stopped = false
        reconnects = 0
        proving?.cancel()
        let recent = provenAt.map { Date().timeIntervalSince($0) < Self.proofReuse } ?? false
        guard prover != nil, !(reuseProof && recent) else {
            connect(url: Self.streamURL(base: base, device: device, display: display, codec: Self.preferredCodec))
            return
        }
        state = .connecting
        proving = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let url = try await self.connectURL()
                guard !self.stopped, !Task.isCancelled else { return }
                self.provenAt = Date()
                self.connect(url: url)
            } catch let e as PresenceError {
                guard !self.stopped, !Task.isCancelled else { return }
                switch e {
                case .canceled:
                    // Rien n'est envoyé au Mac : pas de flux, donc pas de demande là-bas.
                    self.end(.notConnected("\(PresenceClient.biometryName) was canceled. Nothing was sent to the Mac."))
                case .unavailable:
                    self.end(.notConnected("Set up Face ID, Touch ID or a passcode on this device to connect to the Mac."))
                case .server:
                    // Démon sans preuve de présence, ou preuve refusée : l'accord sur le Mac, comme avant.
                    self.connect(url: Self.streamURL(base: self.base, device: self.device, display: self.display,
                                                     codec: Self.preferredCodec))
                }
            } catch {
                guard !self.stopped, !Task.isCancelled else { return }
                self.end(.connectionLost("Could not reach the Mac."))
            }
        }
    }

    public func stop() {
        stopped = true
        proving?.cancel()
        pingTask?.cancel()
        watchdog?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
    }

    /// Nouvelle tentative après une fin de session (bouton « Try again »). Après une coupure,
    /// peu après la dernière preuve : pas de nouveau Face ID (même session, spec 3.2).
    public func retry() {
        var lost = false
        if case .ended(.connectionLost) = state { lost = true }
        stop()
        start(reuseProof: lost)
    }

    /// Envoie une commande. Les commandes d'entrée ne partent qu'en session `live`.
    public func send(_ c: DesktopCommand) {
        if c.isInput, state != .live { return }
        guard let task, let s = c.jsonString else { return }
        task.send(.string(s)) { _ in }
    }

    public func send(_ cs: [DesktopCommand]) { cs.forEach(send) }

    /// Change d'écran : le démon renvoie un format puis une image clé.
    public func selectDisplay(_ id: UInt32) {
        guard id != display else { return }
        display = id
        send(.display(id: id))
    }

    public func requestKeyframe() { send(.keyframe) }

    /// Écran capturé, d'après `hello`.
    public var currentDisplay: DesktopDisplay? {
        displays.first { $0.id == display } ?? displays.first { $0.main } ?? displays.first
    }

    /// Reconnexion : sans nouvelle preuve, le démon garde la précédente 5 minutes.
    private func connect() {
        connect(url: Self.streamURL(base: base, device: device, display: display, codec: Self.preferredCodec))
    }

    private func connect(url: URL?) {
        guard !stopped, let url else { return }
        let t = DaemonClient.shared.webSocketTask(with: url, via: session)
        t.maximumMessageSize = 16 << 20
        task = t
        state = .connecting
        hasVideo = false
        pipe.reset()
        t.resume()
        Self.pump(t, pipe: pipe, owner: DesktopStreamOwner(self))
        pingTask?.cancel()
        pingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.send(.ping(t: CACurrentMediaTime()))
                try? await Task.sleep(for: .seconds(2))
            }
        }
        // Aucune réponse du démon en 10 s : on abandonne (le consentement, lui, a son propre délai).
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled, self.state == .connecting else { return }
            self.end(.connectionLost("No answer from the Mac."))
        }
    }

    private func end(_ r: EndReason) {
        state = .ended(r)
        stopped = true
        proving?.cancel()
        pingTask?.cancel()
        watchdog?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
    }

    /// Réception en chaîne hors du thread principal : l'image va au renderer ici même.
    private nonisolated static func pump(_ t: URLSessionWebSocketTask, pipe: DesktopVideoPipe, owner: DesktopStreamOwner) {
        t.receive { result in
            switch result {
            case .success(.data(let d)):
                let events = pipe.ingest(d)
                if !events.isEmpty {
                    Task { @MainActor in owner.stream?.apply(events, from: t) }
                }
                pump(t, pipe: pipe, owner: owner)
            case .success(.string(let s)):
                Task { @MainActor in owner.stream?.handleText(s, from: t) }
                pump(t, pipe: pipe, owner: owner)
            case .success:
                pump(t, pipe: pipe, owner: owner)
            case .failure(let e):
                let reason = e.localizedDescription
                Task { @MainActor in owner.stream?.receiveFailed(t, reason: reason) }
            }
        }
    }

    private func receiveFailed(_ t: URLSessionWebSocketTask, reason: String) {
        guard task === t, !stopped else { return }
        if case .ended = state { return }
        // Coupure en pleine session : jusqu'à deux reconnexions (le tunnel reprend souvent seul).
        if (state == .live || state == .locked), reconnects < 2 {
            reconnects += 1
            connect()
            return
        }
        end(.connectionLost(state == .connecting ? "Could not reach remote desktop on the Mac." : nil))
    }

    private func apply(_ events: [DesktopVideoPipe.Event], from t: URLSessionWebSocketTask) {
        guard task === t else { return }
        for e in events {
            switch e {
            case .format(let s, let c):
                if videoSize != s { videoSize = s }
                if codec != c { codec = c }
            case .rendered:
                if !hasVideo { hasVideo = true }
                reconnects = 0
            case .fps(let f): if fps != f { fps = f }
            case .needKeyframe: requestKeyframe()
            case .clipboard(let s): clipboardOffer = s
            case .cursor(let p): onCursor?(p)
            }
        }
    }

    private func handleText(_ s: String, from t: URLSessionWebSocketTask) {
        guard task === t, let m = DesktopPackets.parseText(s) else { return }
        switch m {
        case let .hello(list, current):
            displays = list
            if let current { display = current } else if display == nil { display = list.first { $0.main }?.id }
        case let .state(st, message):
            serverMessage = message
            if st == .waitingConsent, let w = DesktopPackets.waitInfo(s) {
                wait = w
                waitDeadline = w.remainingMs > 0 ? Date().addingTimeInterval(TimeInterval(w.remainingMs) / 1000) : nil
            }
            if st == .denied, DesktopPackets.stateReason(s) == "timeout" {
                end(.noAnswer)
                return
            }
            apply(st)
        case .pong(let sent):
            rttMs = max(0, Int((CACurrentMediaTime() - sent) * 1000))
        }
    }

    private func apply(_ st: DesktopServerState) {
        switch st {
        case .waitingConsent:
            watchdog?.cancel()
            state = .waitingConsent
        case .live:
            watchdog?.cancel()
            state = .live
            requestKeyframe()
        case .locked:
            watchdog?.cancel()
            state = .locked
        case .disabled: end(.disabled)
        case .denied: end(.denied)
        case .notAllowed: end(.notAllowed)
        case .permissionMissing: end(.permissionMissing)
        case .unavailable: end(.unavailable)
        case .stopped: end(.stopped)
        }
    }
}

/// Référence faible vers le flux, passée aux rappels de réception.
private final class DesktopStreamOwner: @unchecked Sendable {
    weak var stream: DesktopStream?
    init(_ stream: DesktopStream) { self.stream = stream }
}

/// Décodage hors thread principal : paquets du démon en CMSampleBuffer, donnés au renderer.
/// Appelé depuis un seul rappel de réception à la fois ; le verrou couvre `reset` (principal).
final class DesktopVideoPipe: @unchecked Sendable {
    enum Event: Sendable {
        case format(CGSize, DesktopCodec)
        case rendered
        case fps(Double)
        case needKeyframe
        case clipboard(String)
        case cursor(CGPoint)
    }

    /// Renderer du calque, pris sur le thread principal : `enqueue` et `flush` sont sûrs hors de lui.
    nonisolated(unsafe) private let renderer: AVSampleBufferVideoRenderer
    private let lock = NSLock()
    private var format: CMVideoFormatDescription?
    private var lastFormat: DesktopFormat?
    private var rendered = false
    private var frames = 0
    private var windowStart: CFTimeInterval = 0
    /// Image clé attendue (format neuf ou décodeur perdu) : les images P sont jetées.
    private var awaitingKey = true

    init(renderer: AVSampleBufferVideoRenderer) { self.renderer = renderer }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        format = nil
        lastFormat = nil
        rendered = false
        frames = 0
        windowStart = 0
        awaitingKey = true
    }

    func ingest(_ d: Data) -> [Event] {
        guard let packet = DesktopPackets.parse(d) else { return [] }
        lock.lock(); defer { lock.unlock() }
        switch packet {
        case .format(let f): return setFormat(f)
        case .frame(let f): return enqueue(f)
        case .clipboard(let s): return [.clipboard(s)]
        case .cursor(let p): return [.cursor(p)]
        }
    }

    /// Description de format pour des jeux de paramètres (pur, testé).
    static func formatDescription(_ f: DesktopFormat) -> CMVideoFormatDescription? {
        var fmt: CMFormatDescription?
        let status = f.parameterSets.withDesktopParameterPointers { ptrs, sizes -> OSStatus in
            switch f.codec {
            case .h264:
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: ptrs.count,
                    parameterSetPointers: ptrs.baseAddress!, parameterSetSizes: sizes.baseAddress!,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
            case .hevc:
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: ptrs.count,
                    parameterSetPointers: ptrs.baseAddress!, parameterSetSizes: sizes.baseAddress!,
                    nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)
            }
        }
        return status == noErr ? fmt : nil
    }

    private func setFormat(_ f: DesktopFormat) -> [Event] {
        guard f != lastFormat else { return [] }
        guard let fmt = Self.formatDescription(f) else { return [.needKeyframe] }
        let changedCodec = lastFormat?.codec != f.codec
        format = fmt
        lastFormat = f
        if changedCodec { renderer.flush() }
        awaitingKey = true
        return [.format(CGSize(width: f.width, height: f.height), f.codec)]
    }

    private func enqueue(_ f: DesktopFrame) -> [Event] {
        guard let format else { return [.needKeyframe] }
        var events: [Event] = []
        if renderer.status == .failed {
            // Décodeur perdu (retour d'arrière-plan) : on repart d'une image clé.
            renderer.flush()
            awaitingKey = true
        }
        if awaitingKey && !f.keyframe { return [.needKeyframe] }
        awaitingKey = false
        let nal = f.nal
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: nal.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: nal.count, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return [] }
        let copied = nal.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: nal.count)
        }
        guard copied == noErr else { return [] }
        var sample: CMSampleBuffer?
        var sampleSize = nal.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample) == noErr,
              let sample else { return [] }
        if let a = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(a) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(a, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !f.keyframe {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        renderer.enqueue(sample)
        if !rendered { rendered = true; events.append(.rendered) }
        let now = CACurrentMediaTime()
        if windowStart == 0 { windowStart = now }
        frames += 1
        if now - windowStart >= 0.5 {
            events.append(.fps((Double(frames) / (now - windowStart)).rounded()))
            frames = 0
            windowStart = now
        }
        return events
    }
}

private extension Array where Element == Data {
    /// Pointeurs et tailles stables des jeux de paramètres, le temps de l'appel.
    func withDesktopParameterPointers<R>(_ body: (UnsafeBufferPointer<UnsafePointer<UInt8>>, UnsafeBufferPointer<Int>) -> R) -> R {
        let copies = map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: Swift.max(d.count, 1))
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { copies.forEach { $0.deallocate() } }
        let ptrs = copies.map { UnsafePointer($0) }
        let sizes = map(\.count)
        return ptrs.withUnsafeBufferPointer { p in sizes.withUnsafeBufferPointer { s in body(p, s) } }
    }
}
