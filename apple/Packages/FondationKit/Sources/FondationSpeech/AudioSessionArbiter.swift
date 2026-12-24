import Foundation

/// One owner for the shared audio session (#19, G8).
///
/// A dictation holds a lease from the moment the microphone opens until its text is final. While a lease
/// exists, any other feature that would change the session category (picture in picture, read aloud,
/// the raw audio recorder of swipe actions) is refused with a reason it can show: on iOS a category
/// change stops the recording. Owner decision: dictation wins, the other feature waits.
public final class AudioSessionArbiter: @unchecked Sendable {
    public enum Use: String, Sendable {
        case pictureInPicture, readAloud, audioRecorder
        /// A sound or a video of a conversation (#29).
        case mediaPlayback
    }

    /// Posted when a dictation takes the microphone: what plays in the app pauses, else the
    /// recording would hold it (#29).
    public static let dictationBegan = Notification.Name("fondation.audio.dictationBegan")

    public static let shared = AudioSessionArbiter()

    private let lock = NSLock()
    private var leases: Set<UUID> = []

    public init() {}

    /// Takes a lease for a dictation. Keep the token to release it.
    public func acquireDictation() -> UUID {
        let token = UUID()
        lock.withLock { _ = leases.insert(token) }
        NotificationCenter.default.post(name: Self.dictationBegan, object: self)
        return token
    }

    public func release(_ token: UUID?) {
        guard let token else { return }
        lock.withLock { _ = leases.remove(token) }
    }

    public var dictationActive: Bool { lock.withLock { !leases.isEmpty } }

    /// Changes the audio session in `body`, unless a dictation holds it (false). A dictation that starts
    /// meanwhile waits for the end of `body`, so the change never reaches its recording.
    public func unlessDictating(_ body: () -> Void) -> Bool {
        lock.withLock {
            guard leases.isEmpty else { return false }
            body()
            return true
        }
    }

    /// Nil when `use` may change the audio session now, else the reason to show.
    public func refusal(for use: Use) -> String? {
        guard dictationActive else { return nil }
        switch use {
        case .pictureInPicture: return "Picture in picture waits until the dictation ends."
        case .readAloud: return "Read aloud waits until the dictation ends."
        case .audioRecorder: return "Finish the dictation before recording audio."
        case .mediaPlayback: return "Playback waits until the dictation ends."
        }
    }
}
