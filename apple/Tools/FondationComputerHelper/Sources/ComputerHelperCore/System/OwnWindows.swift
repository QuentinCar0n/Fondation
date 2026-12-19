import CoreGraphics
import Synchronization

/// The helper's own on-screen windows (the banner panel), kept out of every capture.
///
/// The banner registers its window number while it is shown and removes it when hidden.
/// Captures read `shared`: a window target among `ids` is refused, a display capture leaves
/// out the apps owning them, and each change bumps `generation`, which drops the cached
/// ScreenCaptureKit content (content fetched before the banner appeared may not list it).
/// `NSWindow.sharingType = .none` is set too, but ScreenCaptureKit does not honour it on every
/// macOS version, so this list is the guarantee.
public final class OwnWindows: Sendable {
    public static let shared = OwnWindows()

    private struct Entry {
        var ids: Set<CGWindowID> = []
        var generation: UInt64 = 0
    }

    private let entry = Mutex(Entry())

    public init() {}

    public var ids: Set<CGWindowID> { entry.withLock { $0.ids } }

    /// Bumped by every effective insert or remove.
    public var generation: UInt64 { entry.withLock { $0.generation } }

    /// Both values in one read.
    var snapshot: (ids: Set<CGWindowID>, generation: UInt64) {
        entry.withLock { ($0.ids, $0.generation) }
    }

    public func insert(_ id: CGWindowID) {
        entry.withLock { if $0.ids.insert(id).inserted { $0.generation &+= 1 } }
    }

    public func remove(_ id: CGWindowID) {
        entry.withLock { if $0.ids.remove(id) != nil { $0.generation &+= 1 } }
    }
}
