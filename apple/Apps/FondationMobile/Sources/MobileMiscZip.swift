import Foundation
import Compression

// [ios-misc] Lecteur ZIP natif (T3 client-runtime/zip/boundedZip.ts + apps/mobile zipTree.ts) :
// répertoire central, entrées stockées (0) ou deflate (8, via Compression), chiffrées refusées.

struct MobileZipEntry: Identifiable, Hashable {
    var id: String { path }
    let path: String
    let sizeBytes: Int
    let compressedBytes: Int
    let method: Int
    let encrypted: Bool
    let localOffset: Int
    var name: String { (path as NSString).lastPathComponent }
}

enum MobileZipError: Error, Equatable {
    case notZip, unsupported, corrupt

    /// [w4] T3 ZIP_ERROR_MESSAGES.
    var text: String {
        switch self {
        case .notZip: "This is not a readable ZIP archive."
        case .unsupported: "This file uses encryption that the preview cannot open."
        case .corrupt: "This ZIP directory is damaged."
        }
    }
}

struct MobileZipArchive {
    let data: Data
    let entries: [MobileZipEntry]
    var fileCount: Int { entries.count }

    static let archiveMaxBytes = 50 * 1024 * 1024
    static let entryMaxBytes = 10 * 1024 * 1024

    init(data: Data) throws {
        self.data = data
        let b = [UInt8](data)
        func u16(_ o: Int) -> Int { o + 1 < b.count ? Int(b[o]) | Int(b[o + 1]) << 8 : 0 }
        func u32(_ o: Int) -> Int { o + 3 < b.count ? u16(o) | u16(o + 2) << 16 : 0 }
        // Fin du répertoire central : signature 0x06054b50, cherchée depuis la fin.
        guard b.count >= 22 else { throw MobileZipError.notZip }
        var eocd = -1
        var i = b.count - 22
        let floor = max(0, b.count - 22 - 65_535)
        while i >= floor {
            if b[i] == 0x50 && b[i + 1] == 0x4b && b[i + 2] == 0x05 && b[i + 3] == 0x06 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw MobileZipError.notZip }
        let count = u16(eocd + 10)
        var o = u32(eocd + 16)
        var out: [MobileZipEntry] = []
        for _ in 0..<count {
            guard u32(o) == 0x02014b50 else { throw MobileZipError.corrupt }
            let flags = u16(o + 8), method = u16(o + 10)
            let csize = u32(o + 20), usize = u32(o + 24)
            let nlen = u16(o + 28), xlen = u16(o + 30), clen = u16(o + 32)
            let local = u32(o + 42)
            guard o + 46 + nlen <= b.count else { throw MobileZipError.corrupt }
            let name = String(decoding: b[(o + 46)..<(o + 46 + nlen)], as: UTF8.self)
            if !name.hasSuffix("/") && !name.hasPrefix("__MACOSX/") {
                out.append(MobileZipEntry(path: name, sizeBytes: usize, compressedBytes: csize, method: method,
                                          encrypted: flags & 1 == 1, localOffset: local))
            }
            o += 46 + nlen + xlen + clen
        }
        entries = out.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    func read(_ e: MobileZipEntry) throws -> Data {
        guard !e.encrypted, e.method == 0 || e.method == 8 else { throw MobileZipError.unsupported }
        let b = data
        let base = b.startIndex
        func u16(_ o: Int) -> Int { Int(b[base + o]) | Int(b[base + o + 1]) << 8 }
        let o = e.localOffset
        guard o + 30 <= b.count else { throw MobileZipError.corrupt }
        let start = o + 30 + u16(o + 26) + u16(o + 28)
        guard start + e.compressedBytes <= b.count else { throw MobileZipError.corrupt }
        let raw = b.subdata(in: (base + start)..<(base + start + e.compressedBytes))
        if e.method == 0 { return raw }
        if e.sizeBytes == 0 { return Data() }
        var dst = Data(count: e.sizeBytes)
        let n = dst.withUnsafeMutableBytes { d in
            raw.withUnsafeBytes { s in
                compression_decode_buffer(d.bindMemory(to: UInt8.self).baseAddress!, e.sizeBytes,
                                          s.bindMemory(to: UInt8.self).baseAddress!, raw.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n == e.sizeBytes else { throw MobileZipError.corrupt }
        return dst
    }
}

/// zipTree.ts : dossiers repliables, nombre de fichiers par dossier.
final class MobileZipNode: Identifiable {
    let path: String
    let label: String
    var entry: MobileZipEntry?
    var children: [MobileZipNode] = []
    var id: String { path }
    init(path: String, label: String, entry: MobileZipEntry? = nil) { self.path = path; self.label = label; self.entry = entry }
    var fileCount: Int { entry != nil ? 1 : children.reduce(0) { $0 + $1.fileCount } }

    static func tree(_ entries: [MobileZipEntry]) -> MobileZipNode {
        let root = MobileZipNode(path: "", label: "")
        for e in entries {
            var node = root
            let parts = e.path.split(separator: "/").map(String.init)
            for (i, p) in parts.enumerated() {
                let path = parts[0...i].joined(separator: "/")
                if i == parts.count - 1 {
                    node.children.append(MobileZipNode(path: path, label: p, entry: e))
                } else if let next = node.children.first(where: { $0.path == path && $0.entry == nil }) {
                    node = next
                } else {
                    let next = MobileZipNode(path: path, label: p)
                    node.children.append(next)
                    node = next
                }
            }
        }
        func sort(_ n: MobileZipNode) {
            n.children.sort { ($0.entry == nil ? 0 : 1, $0.label.lowercased()) < ($1.entry == nil ? 0 : 1, $1.label.lowercased()) }
            n.children.forEach(sort)
        }
        sort(root)
        return root
    }

    /// Lignes visibles : un dossier replié cache ses enfants.
    func rows(collapsed: Set<String>, depth: Int = 0) -> [(MobileZipNode, Int)] {
        var out: [(MobileZipNode, Int)] = []
        for c in children {
            out.append((c, depth))
            if c.entry == nil && !collapsed.contains(c.path) { out += c.rows(collapsed: collapsed, depth: depth + 1) }
        }
        return out
    }
}
