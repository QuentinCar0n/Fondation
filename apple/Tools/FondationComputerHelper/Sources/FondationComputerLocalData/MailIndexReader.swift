import Foundation
import SQLite3

/// One mail of Apple Mail's index, as sent to the daemon (`local_mail_list`).
public struct MailRow: Codable, Equatable, Sendable {
    /// `messages.ROWID`: the id `local_mail_read` takes.
    public var id: Int64
    /// "Name <address>", or the address alone.
    public var from: String
    public var subject: String
    /// Unix time in milliseconds (date received).
    public var dateMs: Int64
    public var unread: Bool
    public var flagged: Bool
    /// The mailbox path as Mail shows it ("INBOX", "[Gmail]/Sent Mail"), without the account.
    public var mailbox: String
    /// Mail's own preview of the body, when it has one (at most 300 characters).
    public var snippet: String?
}

public struct MailListResult: Codable, Equatable, Sendable {
    public var mails: [MailRow]
    /// Unread mails in the inboxes, all accounts (Mail's own counters).
    public var unreadInInbox: Int64
}

/// One mail with its text (`local_mail_read`).
public struct MailMessage: Codable, Equatable, Sendable {
    public var id: Int64
    public var from: String
    public var to: [String]
    public var cc: [String]
    public var subject: String
    public var dateMs: Int64
    public var mailbox: String
    public var unread: Bool
    /// Plain text of the body (HTML turned into text), cut at `maxChars`.
    public var body: String
    /// The body was longer than `maxChars`.
    public var truncated: Bool
    /// File names of the attachments, when the message file lists them.
    public var attachments: [String]
    /// False when Mail has not downloaded the message: `body` is then Mail's preview.
    public var downloaded: Bool
}

public enum MailScope: String, Sendable {
    /// The inboxes of every account.
    case inbox
    /// Sent mailboxes.
    case sent
    /// Every mailbox but trash, junk and drafts.
    case all
}

public enum MailError: Error, Equatable, Sendable {
    /// No Full Disk Access (the index refuses a plain read).
    case noAccess
    /// No Mail data on this Mac (Mail never set up).
    case noMail
    case notFound
    case unreadable(String)
}

/// Reads Apple Mail's index (`~/Library/Mail/V*/MailData/Envelope Index`) read-only, and the
/// message files next to it. Every account set up in Mail is there (iCloud, Gmail, Exchange,
/// IMAP), as far as Mail has synced it. Needs Full Disk Access, like `chat.db`.
public final class MailIndexReader: Sendable {
    public static let maxLimit = 100
    public static let maxBodyChars = 20_000

    /// `~/Library/Mail`.
    public let mailRoot: String

    public init(mailRoot: String = MailIndexReader.defaultRoot) {
        self.mailRoot = mailRoot
    }

    public static var defaultRoot: String {
        (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent("Library/Mail")
    }

    /// The highest `V<n>` folder (V10 on macOS 14 to 26).
    func versionDir() throws(MailError) -> String {
        let fm = FileManager.default
        let entries: [String]
        do {
            entries = try fm.contentsOfDirectory(atPath: mailRoot)
        } catch {
            if let e = MailIndexReader.readOpenErrno(mailRoot), e == EPERM || e == EACCES { throw .noAccess }
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoPermissionError { throw .noAccess }
            throw .noMail
        }
        let versions = entries.compactMap { name -> Int? in
            guard name.hasPrefix("V"), let n = Int(name.dropFirst()) else { return nil }
            return n
        }
        guard let v = versions.max() else { throw .noMail }
        return (mailRoot as NSString).appendingPathComponent("V\(v)")
    }

    var indexPath: String {
        get throws(MailError) { ((try versionDir()) as NSString).appendingPathComponent("MailData/Envelope Index") }
    }

    /// Readable, refused (no Full Disk Access) or absent.
    public func status() -> String {
        do {
            let path = try indexPath
            if let e = Self.readOpenErrno(path) {
                return e == EPERM || e == EACCES ? "full_disk_access" : "no_mail"
            }
            return "ok"
        } catch .noAccess {
            return "full_disk_access"
        } catch {
            return "no_mail"
        }
    }

    // MARK: List

    /// `%MAILBOXES%` becomes the ROWIDs of the scope's mailboxes (integers read from the index).
    /// Gmail keeps a mail once, in All Mail, and files it in INBOX or Sent through `labels`:
    /// both ways count.
    static let listSQL = """
        SELECT m.ROWID, a.address, a.comment, s.subject, m.subject_prefix, m.date_received, m.read, \
        m.flagged, mb.url, su.summary, m.global_message_id
        FROM messages m
        JOIN mailboxes mb ON mb.ROWID = m.mailbox
        LEFT JOIN addresses a ON a.ROWID = m.sender
        LEFT JOIN subjects s ON s.ROWID = m.subject
        LEFT JOIN summaries su ON su.ROWID = m.summary
        WHERE m.deleted = 0
          AND (m.mailbox IN (%MAILBOXES%) OR m.ROWID IN (SELECT message_id FROM labels WHERE mailbox_id IN (%MAILBOXES%)))
          AND m.date_received >= ?1 AND (?2 = 0 OR m.read = 0)
          AND (?3 IS NULL OR s.subject LIKE ?3 ESCAPE '\\' OR a.address LIKE ?3 ESCAPE '\\'
               OR a.comment LIKE ?3 ESCAPE '\\' OR su.summary LIKE ?3 ESCAPE '\\')
        ORDER BY m.date_received DESC LIMIT ?4
        """

    static let mailboxesSQL = "SELECT ROWID, url, unread_count FROM mailboxes"

    /// Newest first. `sinceMs` keeps mails received since then; `query` matches the subject,
    /// the sender and Mail's preview (case ignored). A mail filed in several mailboxes (Gmail
    /// labels) comes once.
    public func list(scope: MailScope, unreadOnly: Bool, sinceMs: Int64?, query: String?, limit: Int)
        throws(MailError) -> MailListResult
    {
        let db = try open()
        defer { sqlite3_close_v2(db) }
        let boxes = try mailboxes(db)
        let unread = boxes.filter { Self.mailbox($0.url, in: .inbox) }.reduce(0) { $0 + $1.unread }
        let ids = boxes.filter { Self.mailbox($0.url, in: scope) }.map { String($0.id) }
        guard !ids.isEmpty else { return MailListResult(mails: [], unreadInInbox: unread) }
        let bounded = min(max(limit, 1), Self.maxLimit)
        let sql = Self.listSQL.replacingOccurrences(of: "%MAILBOXES%", with: ids.joined(separator: ","))
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, (sinceMs ?? 0) / 1000)
        sqlite3_bind_int64(stmt, 2, unreadOnly ? 1 : 0)
        if let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            sqlite3_bind_text(stmt, 3, "%\(Self.escapeLike(q))%", -1, Self.transient)
        } else {
            sqlite3_bind_null(stmt, 3)
        }
        // Duplicates (one mail under several Gmail labels) are dropped after the query.
        sqlite3_bind_int64(stmt, 4, Int64(bounded * 3 + 20))

        var rows: [MailRow] = []
        var seen = Set<Int64>()
        while rows.count < bounded {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw error(rc) }
            let global = sqlite3_column_int64(stmt, 10)
            if global != 0 && !seen.insert(global).inserted { continue }
            rows.append(
                MailRow(
                    id: sqlite3_column_int64(stmt, 0),
                    from: Self.sender(address: Self.string(stmt, 1), name: Self.string(stmt, 2)),
                    subject: (Self.string(stmt, 4) ?? "") + (Self.string(stmt, 3) ?? ""),
                    dateMs: sqlite3_column_int64(stmt, 5) * 1000,
                    unread: sqlite3_column_int64(stmt, 6) == 0,
                    flagged: sqlite3_column_int64(stmt, 7) != 0,
                    mailbox: Self.shownMailbox(Self.string(stmt, 8) ?? "", scope: scope),
                    snippet: Self.snippet(Self.string(stmt, 9))))
        }
        return MailListResult(mails: rows, unreadInInbox: unread)
    }

    private func mailboxes(_ db: OpaquePointer) throws(MailError) -> [(id: Int64, url: String, unread: Int64)] {
        let stmt = try prepare(db, Self.mailboxesSQL)
        defer { sqlite3_finalize(stmt) }
        var out: [(Int64, String, Int64)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((sqlite3_column_int64(stmt, 0), Self.string(stmt, 1) ?? "", sqlite3_column_int64(stmt, 2)))
        }
        return out
    }

    // MARK: Read

    static let readSQL = """
        SELECT m.ROWID, a.address, a.comment, s.subject, m.subject_prefix, m.date_received, m.read, \
        mb.url, su.summary
        FROM messages m
        JOIN mailboxes mb ON mb.ROWID = m.mailbox
        LEFT JOIN addresses a ON a.ROWID = m.sender
        LEFT JOIN subjects s ON s.ROWID = m.subject
        LEFT JOIN summaries su ON su.ROWID = m.summary
        WHERE m.ROWID = ?1
        """

    static let recipientsSQL = """
        SELECT r.type, a.address, a.comment FROM recipients r JOIN addresses a ON a.ROWID = r.address
        WHERE r.message = ?1 ORDER BY r.type, r.position
        """

    public func read(id: Int64, maxChars: Int) throws(MailError) -> MailMessage {
        let db = try open()
        defer { sqlite3_close_v2(db) }
        let stmt = try prepare(db, Self.readSQL)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { throw .notFound }
        guard rc == SQLITE_ROW else { throw error(rc) }
        let url = Self.string(stmt, 7) ?? ""
        var message = MailMessage(
            id: id,
            from: Self.sender(address: Self.string(stmt, 1), name: Self.string(stmt, 2)),
            to: [], cc: [],
            subject: (Self.string(stmt, 4) ?? "") + (Self.string(stmt, 3) ?? ""),
            dateMs: sqlite3_column_int64(stmt, 5) * 1000,
            mailbox: Self.mailboxPath(url),
            unread: sqlite3_column_int64(stmt, 6) == 0,
            body: "", truncated: false, attachments: [], downloaded: false)
        let summary = Self.string(stmt, 8)

        let rstmt = try prepare(db, Self.recipientsSQL)
        defer { sqlite3_finalize(rstmt) }
        sqlite3_bind_int64(rstmt, 1, id)
        while sqlite3_step(rstmt) == SQLITE_ROW {
            let who = Self.sender(address: Self.string(rstmt, 1), name: Self.string(rstmt, 2))
            switch sqlite3_column_int64(rstmt, 0) {
            case 0: message.to.append(who)
            case 1: message.cc.append(who)
            default: break // Bcc and others are not shown.
            }
        }

        let limit = min(max(maxChars, 200), Self.maxBodyChars)
        var text: String?
        if let file = messageFile(id: id, mailboxURL: url),
            let data = FileManager.default.contents(atPath: file),
            let parsed = EmlxMessage.parse(emlx: data)
        {
            message.attachments = parsed.attachments
            if !parsed.text.isEmpty {
                text = parsed.text
                message.downloaded = !file.hasSuffix(".partial.emlx") || !parsed.text.isEmpty
            }
        }
        let body = text ?? summary ?? ""
        message.truncated = body.count > limit
        message.body = message.truncated ? String(body.prefix(limit)) : body
        return message
    }

    /// The message file: `V10/<account>/<a>.mbox/<b>.mbox/<store>/Data/<digits>/Messages/<id>.emlx`,
    /// where `<digits>` are those of `id / 1000`, last first ("Data/3/9" for 93968).
    func messageFile(id: Int64, mailboxURL: String) -> String? {
        guard let version = try? versionDir(), let parts = Self.urlParts(mailboxURL) else { return nil }
        var box = (version as NSString).appendingPathComponent(parts.account)
        for component in parts.path { box = (box as NSString).appendingPathComponent(component + ".mbox") }
        let fm = FileManager.default
        guard let stores = try? fm.contentsOfDirectory(atPath: box) else { return nil }
        let digits = id / 1000 > 0 ? String(String(id / 1000).reversed()).map(String.init) : []
        for store in stores {
            var dir = ((box as NSString).appendingPathComponent(store) as NSString).appendingPathComponent("Data")
            for d in digits { dir = (dir as NSString).appendingPathComponent(d) }
            dir = (dir as NSString).appendingPathComponent("Messages")
            for name in ["\(id).emlx", "\(id).partial.emlx"] {
                let path = (dir as NSString).appendingPathComponent(name)
                if fm.fileExists(atPath: path) { return path }
            }
        }
        return nil
    }

    // MARK: Values

    /// "imap://<account>/[Gmail]/Sent%20Mail" → account and decoded path components.
    static func urlParts(_ url: String) -> (account: String, path: [String])? {
        guard let range = url.range(of: "://") else { return nil }
        let rest = url[range.upperBound...].split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let account = rest.first else { return nil }
        let path = rest.dropFirst().map { $0.removingPercentEncoding ?? $0 }
        return (account, Array(path))
    }

    /// The stored mailbox, or the scope's name for a mail filed there by a Gmail label.
    static func shownMailbox(_ url: String, scope: MailScope) -> String {
        if mailbox(url, in: scope) || scope == .all { return mailboxPath(url) }
        return scope == .inbox ? "INBOX" : "Sent"
    }

    static func mailboxPath(_ url: String) -> String {
        urlParts(url)?.path.joined(separator: "/") ?? ""
    }

    /// Words of mailboxes left out of `.all` (English and French names, Gmail's included).
    static let excluded = ["trash", "bin", "deleted", "junk", "spam", "draft", "corbeille", "indésirable",
                           "brouillon", "supprimé"]
    static let sentWords = ["sent", "envoy"]

    static func mailbox(_ url: String, in scope: MailScope) -> Bool {
        let path = mailboxPath(url).lowercased()
        let last = path.split(separator: "/").last.map(String.init) ?? path
        switch scope {
        case .inbox: return last == "inbox"
        case .sent: return sentWords.contains { last.contains($0) }
        case .all: return !excluded.contains { last.contains($0) }
        }
    }

    static func sender(address: String?, name: String?) -> String {
        let a = (address ?? "").trimmingCharacters(in: .whitespaces)
        let n = (name ?? "").trimmingCharacters(in: .whitespaces)
        if n.isEmpty || n == a { return a }
        return a.isEmpty ? n : "\(n) <\(a)>"
    }

    static func snippet(_ summary: String?) -> String? {
        guard let s = summary?.split(whereSeparator: \.isWhitespace).joined(separator: " "), !s.isEmpty
        else { return nil }
        return s.count > 300 ? String(s.prefix(300)) + "…" : s
    }

    static func escapeLike(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    // MARK: SQLite

    static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func open() throws(MailError) -> OpaquePointer {
        let path = try indexPath
        if let e = Self.readOpenErrno(path) {
            if e == EPERM || e == EACCES { throw .noAccess }
            throw .noMail
        }
        var db: OpaquePointer?
        var uri = URLComponents()
        uri.scheme = "file"
        uri.path = path
        uri.queryItems = [URLQueryItem(name: "mode", value: "ro")]
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        let rc = sqlite3_open_v2(uri.string ?? path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            throw .unreadable("cannot_open")
        }
        sqlite3_busy_timeout(db, 2000)
        sqlite3_exec(db, "PRAGMA query_only = 1", nil, nil, nil)
        return db
    }

    private func prepare(_ db: OpaquePointer, _ sql: String) throws(MailError) -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            throw error(rc)
        }
        return stmt
    }

    private func error(_ rc: Int32) -> MailError {
        .unreadable(String(cString: sqlite3_errstr(rc)))
    }

    private static func string(_ stmt: OpaquePointer, _ column: Int32) -> String? {
        guard sqlite3_column_type(stmt, column) != SQLITE_NULL, let ptr = sqlite3_column_text(stmt, column)
        else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, column))
        return String(decoding: UnsafeBufferPointer(start: ptr, count: count), as: UTF8.self)
    }

    static func readOpenErrno(_ path: String) -> Int32? {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        if fd >= 0 {
            close(fd)
            return nil
        }
        return errno
    }
}
