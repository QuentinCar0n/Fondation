import Foundation
import os

/// Files of the VMs: `<root>/<id>/{config.json,disk.img,aux.img,share/}` and the image cache
/// `<root>/ipsw-cache/<build>.ipsw` (`.part` while downloading).
struct VMStorage: Sendable {
    static let log = Logger(subsystem: "com.ultra.fondation.computer-helper", category: "vm")

    let root: URL

    /// `~/Library/Application Support/Fondation/vms`.
    static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Fondation/vms", isDirectory: true)
    }

    /// `vm_` and a lowercase UUID without dashes.
    static func newID() -> String {
        "vm_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    static func isValidID(_ id: String) -> Bool {
        guard id.hasPrefix("vm_") else { return false }
        let rest = id.dropFirst(3)
        return rest.count == 32 && rest.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    func dir(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    func configURL(_ id: String) -> URL { dir(id).appendingPathComponent("config.json") }
    var cacheDir: URL { root.appendingPathComponent("ipsw-cache", isDirectory: true) }

    /// Cache file of a build. The build comes from Apple's catalog: anything but letters and
    /// digits is dropped so it stays one file name.
    func cachedImage(build: String) -> URL {
        let safe = String(build.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII })
        return cacheDir.appendingPathComponent((safe.isEmpty ? "image" : safe) + ".ipsw")
    }

    func partFile(for image: URL) -> URL { image.appendingPathExtension("part") }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    func save(_ config: VMConfig) throws {
        try FileManager.default.createDirectory(at: dir(config.id), withIntermediateDirectories: true)
        try Self.encoder.encode(config).write(to: configURL(config.id), options: .atomic)
    }

    /// Every readable `config.json` under the root. A VM whose file is unreadable is skipped
    /// (and logged), never deleted.
    func loadAll() -> [VMConfig] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        var out: [VMConfig] = []
        for name in names where Self.isValidID(name) {
            guard let data = try? Data(contentsOf: configURL(name)) else { continue }
            guard let config = try? Self.decoder.decode(VMConfig.self, from: data), config.id == name else {
                Self.log.error("vm_config_unreadable")
                continue
            }
            out.append(config)
        }
        return out
    }

    /// Removes the leftovers of an interrupted download.
    func removePartFiles() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: cacheDir.path) else { return }
        for name in names where name.hasSuffix(".part") {
            try? fm.removeItem(at: cacheDir.appendingPathComponent(name))
        }
    }

    func delete(_ id: String) throws {
        let d = dir(id)
        if FileManager.default.fileExists(atPath: d.path) {
            try FileManager.default.removeItem(at: d)
        }
    }
}
