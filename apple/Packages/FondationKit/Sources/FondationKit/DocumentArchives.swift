import Compression
import Foundation

// Lecture des conteneurs des aperçus de fichiers (T3 filePreview) : ZIP (Office, EPUB, archives)
// et TAR / TAR.GZ. Lecture seule, en mémoire, avec les limites de T3.

/// Une entrée d'archive.
public struct ArchiveEntry: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let size: Int
    public let modified: Date?
    public let isDirectory: Bool
    let method: UInt16
    let compressedSize: Int
    let dataOffset: Int
}

public enum ArchiveError: Error, Equatable {
    case notAnArchive
    case tooManyEntries
    case entryTooLarge
    case damaged
    case unsupportedTar

    /// Messages de T3 (filePreview).
    public var message: String {
        switch self {
        case .notAnArchive: "This archive has no readable entries."
        case .tooManyEntries: "This archive contains more than 2,048 entries."
        case .entryTooLarge: "Entry previews are limited to 10 MB."
        case .damaged: "An archive entry is too large or damaged."
        case .unsupportedTar: "This TAR uses an unsupported numeric format."
        }
    }
}

public enum ArchiveLimits {
    public static let maxEntries = 2048
    public static let maxEntryBytes = 10 * 1024 * 1024
}

private extension Data {
    func u16(_ o: Int) -> UInt16 { guard o + 2 <= count else { return 0 }; return UInt16(self[startIndex + o]) | UInt16(self[startIndex + o + 1]) << 8 }
    func u32(_ o: Int) -> UInt32 { UInt32(u16(o)) | UInt32(u16(o + 2)) << 16 }
}

/// Lecteur ZIP minimal (répertoire central, méthodes stored et deflate).
public struct ZipArchive: Sendable {
    public let data: Data
    public let entries: [ArchiveEntry]

    public init(data: Data) throws {
        self.data = data
        let n = data.count
        guard n >= 22 else { throw ArchiveError.notAnArchive }
        var eocd = -1
        var i = n - 22
        let floor = max(0, n - 65_557)
        while i >= floor {
            if data.u32(i) == 0x0605_4B50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw ArchiveError.notAnArchive }
        let total = Int(data.u16(eocd + 10))
        var p = Int(data.u32(eocd + 16))
        guard total <= ArchiveLimits.maxEntries else { throw ArchiveError.tooManyEntries }
        var out: [ArchiveEntry] = []
        for _ in 0..<total {
            guard p + 46 <= n, data.u32(p) == 0x0201_4B50 else { throw ArchiveError.damaged }
            let method = data.u16(p + 10)
            let time = data.u16(p + 12), date = data.u16(p + 14)
            let csize = Int(data.u32(p + 20)), usize = Int(data.u32(p + 24))
            let nl = Int(data.u16(p + 28)), el = Int(data.u16(p + 30)), cl = Int(data.u16(p + 32))
            let local = Int(data.u32(p + 42))
            guard p + 46 + nl <= n else { throw ArchiveError.damaged }
            let name = String(decoding: data[(data.startIndex + p + 46)..<(data.startIndex + p + 46 + nl)], as: UTF8.self)
            var offset = -1
            if local + 30 <= n, data.u32(local) == 0x0403_4B50 {
                offset = local + 30 + Int(data.u16(local + 26)) + Int(data.u16(local + 28))
            }
            out.append(ArchiveEntry(path: name, size: usize, modified: Self.dosDate(date, time), isDirectory: name.hasSuffix("/"),
                                    method: method, compressedSize: csize, dataOffset: offset))
            p += 46 + nl + el + cl
        }
        entries = out
    }

    static func dosDate(_ d: UInt16, _ t: UInt16) -> Date? {
        var c = DateComponents()
        c.year = 1980 + Int(d >> 9); c.month = Int((d >> 5) & 0xF); c.day = Int(d & 0x1F)
        c.hour = Int(t >> 11); c.minute = Int((t >> 5) & 0x3F); c.second = Int(t & 0x1F) * 2
        return Calendar(identifier: .gregorian).date(from: c)
    }

    public func entry(_ path: String) -> ArchiveEntry? { entries.first { $0.path == path } }

    /// Contenu décompressé d'une entrée (10 Mo au plus).
    public func read(_ e: ArchiveEntry) throws -> Data {
        guard e.size <= ArchiveLimits.maxEntryBytes else { throw ArchiveError.entryTooLarge }
        guard e.dataOffset >= 0, e.dataOffset + e.compressedSize <= data.count else { throw ArchiveError.damaged }
        let raw = data[(data.startIndex + e.dataOffset)..<(data.startIndex + e.dataOffset + e.compressedSize)]
        switch e.method {
        case 0: return Data(raw)
        case 8: return try inflate(Data(raw), expected: e.size)
        default: throw ArchiveError.damaged
        }
    }

    public func read(_ path: String) -> Data? { entry(path).flatMap { try? read($0) } }
    public func text(_ path: String) -> String? { read(path).map { String(decoding: $0, as: UTF8.self) } }
}

/// DEFLATE brut (ZIP, et corps d'un GZIP) avec le framework Compression.
func inflate(_ src: Data, expected: Int) throws -> Data {
    if expected == 0 { return Data() }
    let cap = max(expected, 64)
    var dst = Data(count: cap)
    let written = dst.withUnsafeMutableBytes { d in
        src.withUnsafeBytes { s in
            compression_decode_buffer(d.bindMemory(to: UInt8.self).baseAddress!, cap,
                                      s.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
        }
    }
    guard written > 0 else { throw ArchiveError.damaged }
    return dst.prefix(written)
}

/// TAR (ustar), éventuellement compressé en GZIP.
public struct TarArchive: Sendable {
    public let entries: [ArchiveEntry]
    let data: Data

    public init(data input: Data) throws {
        var d = input
        if d.count > 18, d[d.startIndex] == 0x1F, d[d.startIndex + 1] == 0x8B {
            let flags = d[d.startIndex + 3]
            var p = 10
            if flags & 4 != 0 { p += 2 + Int(d.u16(p)) }
            if flags & 8 != 0 { while p < d.count, d[d.startIndex + p] != 0 { p += 1 }; p += 1 }
            if flags & 16 != 0 { while p < d.count, d[d.startIndex + p] != 0 { p += 1 }; p += 1 }
            if flags & 2 != 0 { p += 2 }
            let isize = Int(d.u32(d.count - 4))
            guard p < d.count - 8 else { throw ArchiveError.damaged }
            d = try inflate(Data(d[(d.startIndex + p)..<(d.endIndex - 8)]), expected: max(isize, 512))
        }
        data = d
        var out: [ArchiveEntry] = []
        var p = 0
        while p + 512 <= d.count {
            let h = d[(d.startIndex + p)..<(d.startIndex + p + 512)]
            if h.allSatisfy({ $0 == 0 }) { break }
            func field(_ o: Int, _ l: Int) -> String {
                String(decoding: h[(h.startIndex + o)..<(h.startIndex + o + l)].prefix { $0 != 0 }, as: UTF8.self)
            }
            let sizeField = field(124, 12).trimmingCharacters(in: .whitespaces)
            if h[h.startIndex + 124] & 0x80 != 0 { throw ArchiveError.unsupportedTar }
            guard let size = Int(sizeField.isEmpty ? "0" : sizeField, radix: 8) else { throw ArchiveError.damaged }
            let mtime = Int(field(136, 12).trimmingCharacters(in: .whitespaces), radix: 8).map { Date(timeIntervalSince1970: TimeInterval($0)) }
            let type = h[h.startIndex + 156]
            var name = field(0, 100)
            let prefix = field(345, 155)
            if !prefix.isEmpty { name = prefix + "/" + name }
            if type == UInt8(ascii: "0") || type == 0 || type == UInt8(ascii: "5") {
                let dir = type == UInt8(ascii: "5") || name.hasSuffix("/")
                out.append(ArchiveEntry(path: dir && !name.hasSuffix("/") ? name + "/" : name, size: size, modified: mtime, isDirectory: dir,
                                        method: 0, compressedSize: size, dataOffset: p + 512))
                if out.count > ArchiveLimits.maxEntries { throw ArchiveError.tooManyEntries }
            }
            p += 512 + ((size + 511) / 512) * 512
        }
        entries = out
    }

    public func read(_ e: ArchiveEntry) throws -> Data {
        guard e.size <= ArchiveLimits.maxEntryBytes else { throw ArchiveError.entryTooLarge }
        guard e.dataOffset + e.size <= data.count else { throw ArchiveError.damaged }
        return Data(data[(data.startIndex + e.dataOffset)..<(data.startIndex + e.dataOffset + e.size)])
    }
}

// MARK: - XML

/// Petit parcours XMLParser : rappels d'ouverture, de texte et de fermeture (noms sans préfixe gardés tels quels).
final class XMLWalk: NSObject, XMLParserDelegate {
    var onStart: (String, [String: String]) -> Void = { _, _ in }
    var onText: (String) -> Void = { _ in }
    var onEnd: (String) -> Void = { _ in }
    func run(_ data: Data) {
        let p = XMLParser(data: data)
        p.delegate = self
        p.shouldResolveExternalEntities = false
        p.parse()
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        onStart(name, attributes)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { onText(string) }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { onEnd(name) }
}

func localName(_ n: String) -> String { n.split(separator: ":").last.map(String.init) ?? n }

/// Chemin relatif résolu dans le ZIP (`../media/x.png` depuis `ppt/slides/`).
func zipResolve(_ base: String, _ rel: String) -> String {
    if rel.hasPrefix("/") { return String(rel.dropFirst()) }
    var parts = base.split(separator: "/").map(String.init)
    for c in rel.split(separator: "/").map(String.init) {
        if c == ".." { if !parts.isEmpty { parts.removeLast() } } else if c != "." { parts.append(c) }
    }
    return parts.joined(separator: "/")
}

/// Relations OOXML (`_rels/x.xml.rels`) : Id vers cible résolue.
func ooxmlRels(_ zip: ZipArchive, for part: String) -> [String: String] {
    let dir = (part as NSString).deletingLastPathComponent
    let rels = (dir.isEmpty ? "" : dir + "/") + "_rels/" + (part as NSString).lastPathComponent + ".rels"
    guard let d = zip.read(rels) else { return [:] }
    var out: [String: String] = [:]
    let w = XMLWalk()
    w.onStart = { n, a in
        if localName(n) == "Relationship", let id = a["Id"], let t = a["Target"] { out[id] = zipResolve(dir, t) }
    }
    w.run(d)
    return out
}
