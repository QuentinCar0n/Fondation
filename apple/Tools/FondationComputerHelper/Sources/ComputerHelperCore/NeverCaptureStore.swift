import Darwin
import Foundation

/// The last `never_capture` list the daemon sent, kept on disk so a helper that restarts in
/// the middle of a turn does not fall back to the defaults (the daemon cannot see a silent
/// restart). File `<data dir>/computer-helper-never-capture.json`, `{"bundleIds": [...]}`,
/// mode 0600, replaced atomically.
public enum NeverCaptureStore {
    public static let fileName = "computer-helper-never-capture.json"

    private struct File: Codable {
        var bundleIds: [String]
    }

    /// The saved list merged with the defaults (defaults first, case ignored). A missing,
    /// unreadable or empty saved list gives the defaults only.
    public static func load(path: String) -> [String] {
        guard let data = FileManager.default.contents(atPath: path),
            let file = try? JSONDecoder().decode(File.self, from: data)
        else { return NeverCapture.defaults }
        var merged = NeverCapture.defaults
        for id in file.bundleIds where !id.isEmpty && !NeverCapture.contains(id, in: merged) {
            merged.append(id)
        }
        return merged
    }

    /// Saves the list as received; `nil` or empty is saved as an empty list (defaults only).
    /// Written to a 0600 temporary file in the same folder, then renamed over the old one.
    public static func save(_ list: [String]?, path: String) throws {
        let data = try JSONEncoder().encode(File(bundleIds: list ?? []))
        let dir = (path as NSString).deletingLastPathComponent
        let temp = (dir as NSString).appendingPathComponent(".\(fileName).\(UUID().uuidString)")
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let synced = fsync(fd) == 0
        close(fd)
        guard written == data.count, synced, rename(temp, path) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            unlink(temp)
            throw POSIXError(code)
        }
    }
}
