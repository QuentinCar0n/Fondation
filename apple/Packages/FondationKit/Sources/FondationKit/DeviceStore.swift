import Foundation

/// Small values that must survive a quit, one file each, in the app's own folder (#16: drafts and outbox).
///
/// Not UserDefaults: its values go through a system service that can stop saving for every app at once,
/// without an error (seen on a Mac on 2026-12-23: `cfprefsd` had no file handle left). A file is on the disk
/// when `write` returns true. A value saved in UserDefaults by an earlier version is read once, then moved.
public struct DeviceStore: @unchecked Sendable {
    let folder: URL
    private let earlier: UserDefaults?

    #if DEBUG
    /// Frame probe of the Mac (MacFrameProbe): the name of a file written on the main thread, and how long that took, in ms.
    @MainActor public static var onWrite: ((_ name: String, _ ms: Double) -> Void)?
    #endif

    public init(folder: URL = Self.appFolder(), earlier: UserDefaults? = .standard) {
        self.folder = folder
        self.earlier = earlier
    }

    /// On the Mac, Application Support is shared by every app of the user: the files go under the bundle id.
    public static func appFolder(bundleId: String? = Bundle.main.bundleIdentifier) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #if os(macOS)
        return base.appendingPathComponent(bundleId ?? "com.ultra.fondation", isDirectory: true)
            .appendingPathComponent("Unsent", isDirectory: true)
        #else
        return base.appendingPathComponent("Unsent", isDirectory: true)
        #endif
    }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name + ".json") }

    public func read<T: Decodable>(_ name: String, as type: T.Type = T.self) -> T? {
        if let data = try? Data(contentsOf: file(name)) {
            if let value = try? JSONDecoder().decode(type, from: data) { return value }
            // Kept aside: the next write must not erase words that a person could still recover.
            let aside = folder.appendingPathComponent(name + ".unreadable.json")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: file(name), to: aside)
        }
        return earlier?.data(forKey: name).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    /// The old file stays whole until the new one is complete.
    @discardableResult
    public func write<T: Encodable>(_ name: String, _ value: T) -> Bool {
        #if DEBUG
        let began = ProcessInfo.processInfo.systemUptime
        defer {
            if Thread.isMainThread { MainActor.assumeIsolated { Self.onWrite?(name, (ProcessInfo.processInfo.systemUptime - began) * 1000) } }
        }
        #endif
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(value).write(to: file(name), options: .atomic)
        } catch { return false }
        if earlier?.object(forKey: name) != nil { earlier?.removeObject(forKey: name) }
        return true
    }
}
