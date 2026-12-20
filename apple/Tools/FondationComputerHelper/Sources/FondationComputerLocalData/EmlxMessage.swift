import Foundation

/// The readable part of one Apple Mail message file (`.emlx`): plain text of the body and the
/// attachments' names. A small MIME reader: multipart (alternative prefers text/plain),
/// base64 and quoted-printable, charsets, RFC 2047 words in names, HTML turned into text.
public struct EmlxMessage: Equatable, Sendable {
    public var text: String
    public var attachments: [String]
    /// The top-level `Reply-To` address, when the message names one (where a reply goes).
    public var replyTo: String? = nil

    /// `.emlx`: a first line with the message's byte count, the RFC 822 message, then Mail's
    /// plist. A file without that first line is read as a bare message.
    public static func parse(emlx data: Data) -> EmlxMessage? {
        let bytes = [UInt8](data)
        guard let nl = bytes.firstIndex(of: 0x0A) else { return nil }
        let head = String(decoding: bytes[..<nl], as: UTF8.self).trimmingCharacters(in: .whitespaces)
        if let count = Int(head), count > 0 {
            let start = nl + 1
            let end = min(bytes.count, start + count)
            return parse(message: Array(bytes[start..<end]))
        }
        return parse(message: bytes)
    }

    public static func parse(message bytes: [UInt8]) -> EmlxMessage? {
        let part = MIMEPart(bytes: bytes)
        var attachments: [String] = []
        let text = part.text(attachments: &attachments)
        let replyTo = part.header("Reply-To").map(EncodedWords.decode)?.trimmingCharacters(in: .whitespaces)
        return EmlxMessage(
            text: clean(text), attachments: attachments, replyTo: replyTo?.isEmpty == false ? replyTo : nil)
    }

    /// Lines trimmed on the right, at most one blank line in a row.
    static func clean(_ text: String) -> String {
        var out: [Substring] = []
        var blank = 0
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            var line = raw
            while let last = line.last, last == " " || last == "\t" || last == "\u{00A0}" { line = line.dropLast() }
            if line.isEmpty {
                blank += 1
                if blank > 1 { continue }
            } else {
                blank = 0
            }
            out.append(line)
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct MIMEPart {
    var headers: [(String, String)]
    var body: [UInt8]

    init(bytes: [UInt8]) {
        let (h, b) = Self.split(bytes)
        headers = Self.headers(h)
        body = b
    }

    func header(_ name: String) -> String? {
        headers.first { $0.0.caseInsensitiveCompare(name) == .orderedSame }?.1
    }

    var contentType: (type: String, params: [String: String]) {
        Self.parameters(header("Content-Type") ?? "text/plain")
    }

    var isAttachment: Bool {
        let d = Self.parameters(header("Content-Disposition") ?? "")
        return d.type == "attachment" || (filename != nil && !contentType.type.hasPrefix("text/"))
    }

    var filename: String? {
        let d = Self.parameters(header("Content-Disposition") ?? "").params
        let name = d["filename"] ?? contentType.params["name"]
        return name.map(EncodedWords.decode)
    }

    /// Text of this part and its children; attachments' names go to `attachments`.
    func text(attachments: inout [String]) -> String {
        let ct = contentType
        if ct.type.hasPrefix("multipart/"), let boundary = ct.params["boundary"] {
            let parts = Self.multipart(body, boundary: boundary).map(MIMEPart.init(bytes:))
            if ct.type == "multipart/alternative" {
                // The richest readable choice: text/plain first, else the last one that reads.
                if let plain = parts.first(where: { $0.contentType.type == "text/plain" && !$0.isAttachment }) {
                    return plain.text(attachments: &attachments)
                }
                for p in parts.reversed() {
                    let t = p.text(attachments: &attachments)
                    if !t.isEmpty { return t }
                }
                return ""
            }
            return parts.map { $0.text(attachments: &attachments) }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        if isAttachment {
            if let f = filename { attachments.append(f) }
            return ""
        }
        if ct.type == "message/rfc822" {
            return MIMEPart(bytes: decoded).text(attachments: &attachments)
        }
        guard ct.type.hasPrefix("text/") || ct.type.isEmpty else {
            if let f = filename { attachments.append(f) }
            return ""
        }
        let string = Charset.decode(decoded, charset: ct.params["charset"])
        return ct.type == "text/html" ? HTMLText.plain(string) : string
    }

    /// The body after its Content-Transfer-Encoding.
    var decoded: [UInt8] {
        switch (header("Content-Transfer-Encoding") ?? "").trimmingCharacters(in: .whitespaces).lowercased() {
        case "base64":
            let compact = body.filter { !($0 == 0x0A || $0 == 0x0D || $0 == 0x20 || $0 == 0x09) }
            return Data(base64Encoded: Data(compact), options: .ignoreUnknownCharacters).map { [UInt8]($0) } ?? []
        case "quoted-printable":
            return QuotedPrintable.decode(body)
        default:
            return body
        }
    }

    // MARK: Parsing

    /// Headers and body, split at the first empty line.
    static func split(_ bytes: [UInt8]) -> ([UInt8], [UInt8]) {
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x0A {
                if i + 1 < bytes.count, bytes[i + 1] == 0x0A { return (Array(bytes[..<i]), Array(bytes[(i + 2)...])) }
                if i + 2 < bytes.count, bytes[i + 1] == 0x0D, bytes[i + 2] == 0x0A {
                    return (Array(bytes[..<i]), Array(bytes[(i + 3)...]))
                }
            }
            i += 1
        }
        return (bytes, [])
    }

    /// Unfolded headers, names as written, values with RFC 2047 words left as they are.
    static func headers(_ bytes: [UInt8]) -> [(String, String)] {
        let text = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\r", with: "")
        var out: [(String, String)] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if let first = line.first, first == " " || first == "\t", !out.isEmpty {
                out[out.count - 1].1 += " " + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                out.append((String(line[..<colon]).trimmingCharacters(in: .whitespaces),
                            String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)))
            }
        }
        return out
    }

    /// "text/plain; charset=utf-8; name=\"a b.pdf\"" → ("text/plain", ["charset": "utf-8", ...]).
    static func parameters(_ value: String) -> (type: String, params: [String: String]) {
        var parts: [String] = []
        var current = ""
        var quoted = false
        for c in value {
            if c == "\"" { quoted.toggle(); continue }
            if c == ";" && !quoted { parts.append(current); current = ""; continue }
            current.append(c)
        }
        parts.append(current)
        let type = parts.first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        var params: [String: String] = [:]
        for p in parts.dropFirst() {
            guard let eq = p.firstIndex(of: "=") else { continue }
            var key = p[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let val = p[p.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            // RFC 2231 continuations and charsets ("filename*0*=utf-8''..."): kept simple.
            if key.hasSuffix("*") || key.contains("*0") {
                key = String(key.prefix { $0 != "*" })
                let decoded = val.split(separator: "'", maxSplits: 2).last.map { String($0).removingPercentEncoding ?? String($0) } ?? val
                params[key, default: ""] += decoded
            } else {
                params[key] = val
            }
        }
        return (type, params)
    }

    /// The parts between `--boundary` lines, without the preamble and the epilogue.
    static func multipart(_ body: [UInt8], boundary: String) -> [[UInt8]] {
        let marker = Array(("--" + boundary).utf8)
        var parts: [[UInt8]] = []
        var lineStart = 0
        var partStart: Int?
        var i = 0
        while i <= body.count {
            if i == body.count || body[i] == 0x0A {
                var line = body[lineStart..<i]
                if line.last == 0x0D { line = line.dropLast() }
                if line.starts(with: marker) {
                    if let s = partStart {
                        var end = lineStart
                        if end > s, body[end - 1] == 0x0A { end -= 1 }
                        if end > s, body[end - 1] == 0x0D { end -= 1 }
                        parts.append(Array(body[s..<max(s, end)]))
                    }
                    let closing = line.dropFirst(marker.count).starts(with: Array("--".utf8))
                    if closing { return parts }
                    partStart = i + 1
                }
                lineStart = i + 1
            }
            i += 1
        }
        if let s = partStart, s < body.count { parts.append(Array(body[s...])) }
        return parts
    }
}

enum QuotedPrintable {
    static func decode(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x3D { // "="
                if i + 1 < bytes.count, bytes[i + 1] == 0x0A { i += 2; continue }
                if i + 2 < bytes.count, bytes[i + 1] == 0x0D, bytes[i + 2] == 0x0A { i += 3; continue }
                if i + 2 < bytes.count, let h = hex(bytes[i + 1]), let l = hex(bytes[i + 2]) {
                    out.append(h << 4 | l)
                    i += 3
                    continue
                }
            }
            out.append(b)
            i += 1
        }
        return out
    }

    static func hex(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: b - 0x30
        case 0x41...0x46: b - 0x41 + 10
        case 0x61...0x66: b - 0x61 + 10
        default: nil
        }
    }
}

enum Charset {
    static func decode(_ bytes: [UInt8], charset: String?) -> String {
        let data = Data(bytes)
        if let name = charset?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
            let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if cf != kCFStringEncodingInvalidId {
                let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
                if let s = String(data: data, encoding: enc) { return s }
            }
        }
        if let s = String(data: data, encoding: .utf8) { return s }
        return String(data: data, encoding: .isoLatin1) ?? String(decoding: bytes, as: UTF8.self)
    }
}

/// RFC 2047 encoded words ("=?utf-8?Q?R=C3=A9union?=").
enum EncodedWords {
    static func decode(_ value: String) -> String {
        guard value.contains("=?") else { return value }
        let pattern = #"=\?([^?]+)\?([bBqQ])\?([^?]*)\?="#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return value }
        let ns = value as NSString
        var out = ""
        var last = 0
        var previousWasWord = false
        for m in re.matches(in: value, range: NSRange(location: 0, length: ns.length)) {
            let between = ns.substring(with: NSRange(location: last, length: m.range.location - last))
            // Whitespace between two encoded words is dropped (RFC 2047 6.2).
            if !(previousWasWord && between.trimmingCharacters(in: .whitespaces).isEmpty) { out += between }
            let charset = ns.substring(with: m.range(at: 1))
            let mode = ns.substring(with: m.range(at: 2)).uppercased()
            let text = ns.substring(with: m.range(at: 3))
            let bytes: [UInt8]
            if mode == "B" {
                bytes = Data(base64Encoded: text, options: .ignoreUnknownCharacters).map { [UInt8]($0) } ?? []
            } else {
                bytes = QuotedPrintable.decode(Array(text.replacingOccurrences(of: "_", with: " ").utf8))
            }
            out += Charset.decode(bytes, charset: charset)
            last = m.range.location + m.range.length
            previousWasWord = true
        }
        out += ns.substring(from: last)
        return out
    }
}

/// HTML to readable text, without WebKit: blocks become line breaks, tags go, entities are
/// decoded. Good enough for a model to read a newsletter or a reply.
enum HTMLText {
    static func plain(_ html: String) -> String {
        var s = html
        for (pattern, replacement) in [
            (#"(?is)<(script|style|head|title)[^>]*>.*?</\1>"#, ""),
            (#"(?is)<!--.*?-->"#, ""),
            (#"(?i)<br\s*/?>"#, "\n"),
            (#"(?i)</(p|div|tr|li|h[1-6]|table|blockquote|section|article)>"#, "\n"),
            (#"(?i)<li[^>]*>"#, "\n• "),
            (#"(?i)</t[dh]>"#, " "),
            (#"(?s)<[^>]+>"#, ""),
            (#"[ \t\u{00A0}]+"#, " "),
        ] {
            s = s.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return entities(s)
    }

    static let named: [String: String] = [
        "nbsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "#39": "'",
        "eacute": "é", "egrave": "è", "ecirc": "ê", "agrave": "à", "acirc": "â", "ccedil": "ç",
        "ocirc": "ô", "ucirc": "û", "ugrave": "ù", "icirc": "î", "euro": "€", "rsquo": "’", "lsquo": "‘",
        "rdquo": "”", "ldquo": "“", "hellip": "…", "mdash": "—", "ndash": "–", "laquo": "«", "raquo": "»",
        "copy": "©", "reg": "®", "zwnj": "", "zwj": "",
    ]

    static func entities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        guard let re = try? NSRegularExpression(pattern: "&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);") else { return s }
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let name = ns.substring(with: m.range(at: 1))
            if name.hasPrefix("#x"), let v = UInt32(name.dropFirst(2), radix: 16), let u = Unicode.Scalar(v) {
                out.unicodeScalars.append(u)
            } else if name.hasPrefix("#"), let v = UInt32(name.dropFirst()), let u = Unicode.Scalar(v) {
                out.unicodeScalars.append(u)
            } else if let r = named[name.lowercased()] {
                out += r
            } else {
                out += ns.substring(with: m.range)
            }
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }
}
