import AVFoundation

/// The player of one sound or video (#29).
///
/// The system gives a file up after about ten seconds without a byte, for good. Over the remote
/// connection that is a slow moment, not the end: what came is on disk, so the file is opened again
/// at the same place while the person still wants it.
@MainActor
final class MediaEngine {
    enum State: Equatable {
        case loading, playing, paused, ended
        case failed(MediaFileError)
    }

    let file: MediaFile
    let player = AVPlayer()
    private(set) var state = State.paused
    /// Seconds. The file's own length once it is known, else what its item says.
    private(set) var duration: Double
    private(set) var position: Double
    /// The state, the length or the position changed, or the file was given up while it was paused.
    var onChange: @MainActor () -> Void = {}
    /// The controls of the system started the player by themselves. The owner applies the rules of
    /// `MediaPlayback`, which they do not know.
    var onOutsideStart: @MainActor () -> Void = {}

    private let cache: MediaFileCache
    private var asset: AVURLAsset?
    private var watches: [NSKeyValueObservation] = []
    private var itemWatches: [NSKeyValueObservation] = []
    private var itemTokens: [any NSObjectProtocol] = []
    private var clock: Any?
    /// What the person asked last. The player can still wait for its bytes.
    private(set) var wanted = false
    /// Told to play: before, a stopped player only waits for the audio session.
    private var started = false
    /// It was stopped by the system, at this time: a call, headphones pulled out.
    private(set) var stoppedAt: ContinuousClock.Instant?
    /// Seeks on their way in the file opened last.
    private var seeks = 0
    private var opened = 0
    private var reopened = 0
    private static let maxReopened = 12
    /// No connection: nobody refused.
    private static let away: Set<URLError.Code> = [.timedOut, .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost]
    /// The item gave up: it never plays again, even when it does not say so.
    private(set) var gaveUp = false
    /// It played since the file was opened last.
    private var moved = false
    /// It gave up, or a read of its bytes failed: at best it stops at the end of what came.
    private var spent: Bool { gaveUp || player.currentItem?.status == .failed || MediaStream.failure(of: asset) != nil }

    init(_ file: MediaFile, at start: Double = 0, cache: MediaFileCache = .shared) {
        self.file = file
        self.cache = cache
        position = max(0, start)
        duration = file.seconds
        watches = [player.observe(\.timeControlStatus) { @Sendable [weak self] _, _ in Task { @MainActor in self?.refresh() } }]
        clock = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { @Sendable [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
    }

    /// The bytes start to come. `play()` follows when the audio session is ready.
    func prepare() {
        wanted = true
        started = false
        stoppedAt = nil
        reopened = 0
        if file.isElsewhere {
            wanted = false
            return set(.failed(.elsewhere))
        }
        if asset == nil || spent { open() }
        if player.timeControlStatus != .playing { set(.loading) }
    }

    /// Opens the file again at the same place, for the controls of the system.
    func renew() { open() }

    func play() {
        guard wanted, asset != nil else { return }
        started = true
        player.play()
        refresh()
    }

    func pause() {
        wanted = false
        started = false
        player.pause()
        if case .failed = state { return }
        if state != .ended { set(.paused) }
    }

    func seek(to seconds: Double) {
        position = max(0, duration > 0 ? min(seconds, duration) : seconds)
        onChange()
        guard asset != nil else { return }
        seeks += 1
        let mine = opened
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { @Sendable [weak self] _ in
            Task { @MainActor in self?.arrived(mine) }
        }
    }

    /// A video without a sound, a screen recording most of the time.
    func isSilent() async -> Bool {
        guard file.kind == .video, let asset, let tracks = try? await asset.loadTracks(withMediaType: .audio) else { return false }
        return tracks.isEmpty
    }

    func close() {
        wanted = false
        (onChange, onOutsideStart) = ({}, {})
        if let clock { player.removeTimeObserver(clock) }
        (clock, watches) = (nil, [])
        forgetItem()
        player.replaceCurrentItem(with: nil)
    }

    // MARK: The item

    private func open() {
        forgetItem()
        let asset = MediaStream.asset(file, cache: cache), item = AVPlayerItem(asset: asset)
        self.asset = asset
        itemWatches = [
            item.observe(\.status) { @Sendable [weak self] _, _ in Task { @MainActor in self?.refresh() } },
            item.observe(\.duration) { @Sendable [weak self] _, _ in Task { @MainActor in self?.refresh() } },
        ]
        itemTokens = [
            on(AVPlayerItem.didPlayToEndTimeNotification, item) { me, _ in
                // The end of what came, not of the file.
                if MediaStream.failure(of: me.asset) != nil, me.position < me.duration - 1 { return me.failed(nil) }
                me.wanted = false
                me.player.pause()
                me.set(.ended)
            },
            on(AVPlayerItem.failedToPlayToEndTimeNotification, item) { me, error in me.failed(error) },
        ]
        player.replaceCurrentItem(with: item)
        if position > 0 { seek(to: position) }
    }

    private func forgetItem() {
        itemTokens.forEach(NotificationCenter.default.removeObserver)
        (itemTokens, itemWatches, asset, seeks, gaveUp, moved) = ([], [], nil, 0, false, false)
        opened += 1
    }

    private func on(_ name: Notification.Name, _ item: AVPlayerItem, _ body: @escaping @MainActor (MediaEngine, (any Error)?) -> Void) -> any NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { @Sendable [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? any Error
            MainActor.assumeIsolated { if let self { body(self, error) } }
        }
    }

    private func arrived(_ of: Int) {
        // The seek of a file that was opened again since says nothing of this one.
        guard of == opened else { return }
        seeks = max(0, seeks - 1)
        onChange()
    }

    private func tick(_ seconds: Double) {
        // On its way to another place, the player still says the old one.
        guard seeks == 0, asset != nil, seconds.isFinite else { return }
        // Rounded, the place it was sent to can be a little after the one that was asked.
        if seconds > position + 0.01 { (reopened, moved) = (0, true) }
        guard seconds != position else { return }
        position = seconds
        onChange()
    }

    private func refresh() {
        guard asset != nil else { return }
        // The controls of the system play the player itself.
        let outside = !wanted && player.rate > 0
        if outside, spent {
            open()
            player.play()
        }
        guard let item = player.currentItem else { return }
        if item.status == .failed { return failed(item.error) }
        let length = item.duration.seconds
        if length.isFinite, length > 0, length != duration {
            duration = length
            onChange()
        }
        switch player.timeControlStatus {
        case .playing, .waitingToPlayAtSpecifiedRate:
            guard wanted || outside else { return }
            wanted = true
            started = true
            set(player.timeControlStatus == .playing ? .playing : .loading)
            if outside { onOutsideStart() }
        case .paused:
            if case .failed = state { return }
            guard started || !wanted, state != .ended else { return }
            if wanted { stoppedAt = .now }
            wanted = false
            started = false
            set(.paused)
        @unknown default: break
        }
    }

    private func failed(_ error: (any Error)?) {
        let known = gaveUp
        gaveUp = true
        // Paused, the file only prepared what comes next: it opens again on the next play.
        guard wanted else {
            if !known { onChange() }
            return
        }
        let why = MediaStream.failure(of: asset), code = (error as? URLError)?.code
        // The system stopped waiting. A read ahead that was lost while the file played is worth another
        // one too: the host can be back.
        if why == nil ? code == .timedOut : (why == .offline && moved), reopened < Self.maxReopened {
            reopened += 1
            open()
            set(.loading)
            if started { player.play() }
            return
        }
        wanted = false
        started = false
        // Else it would start by itself once its bytes come after all.
        player.pause()
        let broken = MediaFileError.refused(file.kind == .video ? "This video cannot be played." : "This sound cannot be played.")
        set(.failed(why ?? (code.map(Self.away.contains) == true ? .offline : broken)))
    }

    private func set(_ new: State) {
        guard state != new else { return }
        state = new
        onChange()
    }
}
