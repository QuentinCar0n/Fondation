import Foundation
import SQLite3

/// One message of `chat.db`, as sent to the daemon (`imessage_poll`).
///
/// Rows are reported as they are: the daemon (`IMessageChannel::classify`) drops messages
/// from the user, non iMessage services, group chats, stale rows and empty texts.
public struct IMessageRow: Codable, Equatable, Sendable {
    public var rowid: Int64
    public var guid: String
    public var handle: String?
    public var chatGuid: String?
    /// True unless the message belongs to a 1:1 chat (`chat.style = 45`). A message with no
    /// chat counts as a group, so it is never answered (plan decision 2, fail closed).
    public var isGroup: Bool
    public var isFromMe: Bool
    public var service: String?
    public var text: String?
    /// Unix time in milliseconds.
    public var dateMs: Int64

    private enum CodingKeys: String, CodingKey {
        case rowid, guid, handle, chatGuid, isGroup, isFromMe, service, text, dateMs
    }

    /// Every key is written, `nil` as JSON `null` (the interface writes `"text": null`), so
    /// the daemon never depends on serde defaults for an absent key.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(rowid, forKey: .rowid)
        try c.encode(guid, forKey: .guid)
        try c.encode(handle, forKey: .handle)
        try c.encode(chatGuid, forKey: .chatGuid)
        try c.encode(isGroup, forKey: .isGroup)
        try c.encode(isFromMe, forKey: .isFromMe)
        try c.encode(service, forKey: .service)
        try c.encode(text, forKey: .text)
        try c.encode(dateMs, forKey: .dateMs)
    }

    public init(
        rowid: Int64, guid: String, handle: String?, chatGuid: String?, isGroup: Bool,
        isFromMe: Bool, service: String?, text: String?, dateMs: Int64
    ) {
        self.rowid = rowid
        self.guid = guid
        self.handle = handle
        self.chatGuid = chatGuid
        self.isGroup = isGroup
        self.isFromMe = isFromMe
        self.service = service
        self.text = text
        self.dateMs = dateMs
    }
}

public struct IMessagePollResult: Codable, Equatable, Sendable {
    /// Highest ROWID read, skipped rows included, so the daemon's cursor passes them. Equal to
    /// `afterRowid` when nothing was read; `MAX(ROWID)` when `afterRowid` is nil.
    public let maxRowid: Int64
    public let rows: [IMessageRow]
    /// The real `MAX(ROWID)` of the base at this poll (0 when empty). Below the daemon's
    /// cursor, the base was recreated: the daemon resyncs.
    public let dbMaxRowid: Int64
    /// Identity of the `chat.db` file (`<inode>-<birth seconds>.<nanoseconds>`), stable while
    /// the file lives. A new value means a new base: the daemon resyncs. Null when `stat`
    /// fails.
    public let dbId: String?

    public init(maxRowid: Int64, rows: [IMessageRow], dbMaxRowid: Int64, dbId: String?) {
        self.maxRowid = maxRowid
        self.rows = rows
        self.dbMaxRowid = dbMaxRowid
        self.dbId = dbId
    }

    private enum CodingKeys: String, CodingKey {
        case maxRowid, rows, dbMaxRowid, dbId
    }

    /// Every key is written, a nil `dbId` as `null`.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(maxRowid, forKey: .maxRowid)
        try c.encode(rows, forKey: .rows)
        try c.encode(dbMaxRowid, forKey: .dbMaxRowid)
        try c.encode(dbId, forKey: .dbId)
    }
}

public enum ChatDBError: Error, Equatable, Sendable {
    /// The file cannot be opened: Full Disk Access is off (or there is no `chat.db`).
    case noAccess
    /// Opened but not readable as expected. The payload is SQLite's fixed text for the result
    /// code, never a value read from the database.
    case unreadable(String)
}

/// Reads `chat.db` without ever writing to it.
///
/// - Opened at each `poll` with `SQLITE_OPEN_READONLY` and the URI `file:...?mode=ro`, plus
///   `PRAGMA query_only`. Never `immutable=1`: Messages writes through the WAL, and an
///   immutable open would not see those rows.
/// - Every value from the daemon goes through bound parameters.
/// - Nothing here logs: message texts and handles never reach a log line.
public final class ChatDBReader: Sendable {
    /// Rows per poll at most.
    public static let maxLimit = 500
    /// Seconds between 1970-01-01 and 2001-01-01 (Apple's reference date), in milliseconds.
    static let appleEpochOffsetMs: Int64 = 978_307_200_000
    /// Modern `message.date` is in nanoseconds since 2001; old rows are in seconds.
    static let nanosecondThreshold: Int64 = 1_000_000_000_000
    static let oneToOneStyle: Int64 = 45
    /// U+FFFC, the placeholder Messages puts in `text` for each attachment.
    static let objectReplacement: Character = "\u{FFFC}"

    public static var defaultPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return (home as NSString).appendingPathComponent("Library/Messages/chat.db")
    }

    public let path: String

    public init(path: String) {
        self.path = path
    }

    static let pollSQL = """
        SELECT m.ROWID, m.guid, m.text, m.attributedBody, m.is_from_me, m.date, m.service, \
        m.item_type, m.associated_message_type, h.id, c.guid, c.style
        FROM message m
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        LEFT JOIN chat c ON c.ROWID = cmj.chat_id
        WHERE m.ROWID > ?1
        ORDER BY m.ROWID ASC, (c.style IS 45) ASC LIMIT ?2
        """

    static let maxSQL = "SELECT MAX(ROWID) FROM message"

    /// `afterRowid == nil`: no rows, `maxRowid = MAX(ROWID)` (the daemon sets its cursor
    /// there, plan decision 4). Otherwise up to `limit` rows (clamped to 1...500) after it.
    /// Both forms also carry `dbMaxRowid` and `dbId`, so the daemon sees a recreated base.
    public func poll(afterRowid: Int64?, limit: Int) throws(ChatDBError) -> IMessagePollResult {
        let dbId = Self.fileIdentity(path)
        let db = try open()
        defer { sqlite3_close_v2(db) }
        let dbMax = try readMaxRowid(db)

        guard let after = afterRowid else {
            return IMessagePollResult(maxRowid: dbMax, rows: [], dbMaxRowid: dbMax, dbId: dbId)
        }

        let bounded = min(max(limit, 1), Self.maxLimit)
        let stmt = try prepare(db, Self.pollSQL)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, after)
        sqlite3_bind_int64(stmt, 2, Int64(bounded))

        var rows: [IMessageRow] = []
        var maxRowid = after
        var lastRowid: Int64?
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw error(rc) }
            let rowid = sqlite3_column_int64(stmt, 0)
            // A message joined to two chats comes twice in a row: keep the first. The order
            // puts any chat that is not 1:1 first, so such a message is always a group.
            if rowid == lastRowid { continue }
            lastRowid = rowid
            maxRowid = max(maxRowid, rowid)
            // Reactions (tapbacks) and system rows (renames, members) are passed over; the
            // cursor still moves past them.
            if sqlite3_column_int64(stmt, 7) != 0 || sqlite3_column_int64(stmt, 8) != 0 {
                continue
            }
            let style: Int64? =
                sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 11)
            rows.append(
                IMessageRow(
                    rowid: rowid,
                    guid: Self.string(stmt, 1) ?? "",
                    handle: Self.string(stmt, 9),
                    chatGuid: Self.string(stmt, 10),
                    isGroup: style != Self.oneToOneStyle,
                    isFromMe: sqlite3_column_int64(stmt, 4) != 0,
                    service: Self.string(stmt, 6),
                    text: Self.messageText(text: Self.string(stmt, 2), body: Self.blob(stmt, 3)),
                    dateMs: Self.unixMs(appleDate: sqlite3_column_int64(stmt, 5))))
        }
        return IMessagePollResult(maxRowid: maxRowid, rows: rows, dbMaxRowid: dbMax, dbId: dbId)
    }

    private func readMaxRowid(_ db: OpaquePointer) throws(ChatDBError) -> Int64 {
        let stmt = try prepare(db, Self.maxSQL)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW || rc == SQLITE_DONE else { throw error(rc) }
        return rc == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : 0
    }

    /// `<inode>-<birth seconds>.<nanoseconds>` of the file, `nil` when `stat` fails. A base
    /// deleted and created again gets a new inode or birth time.
    static func fileIdentity(_ path: String) -> String? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return "\(st.st_ino)-\(st.st_birthtimespec.tv_sec).\(st.st_birthtimespec.tv_nsec)"
    }

    // MARK: - Values

    /// `text`, else the decoded `attributedBody`, else nil. Attachment placeholders (U+FFFC)
    /// are removed; a text left blank is nil (a photo alone is not a text, plan decision 1).
    static func messageText(text: String?, body: Data?) -> String? {
        var raw = text
        if raw?.isEmpty ?? true, let body {
            raw = AttributedBodyDecoder.text(from: body)
        }
        guard var value = raw else { return nil }
        value.removeAll { $0 == objectReplacement }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
    }

    static func unixMs(appleDate: Int64) -> Int64 {
        let sinceAppleEpochMs: Int64
        if appleDate > nanosecondThreshold || appleDate < -nanosecondThreshold {
            sinceAppleEpochMs = appleDate / 1_000_000
        } else {
            sinceAppleEpochMs = appleDate.multipliedReportingOverflow(by: 1000).partialValue
        }
        return sinceAppleEpochMs.addingReportingOverflow(appleEpochOffsetMs).partialValue
    }

    private static func string(_ stmt: OpaquePointer, _ column: Int32) -> String? {
        guard sqlite3_column_type(stmt, column) != SQLITE_NULL,
            let ptr = sqlite3_column_text(stmt, column)
        else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, column))
        let buffer = UnsafeBufferPointer(start: ptr, count: count)
        return String(decoding: buffer, as: UTF8.self)
    }

    private static func blob(_ stmt: OpaquePointer, _ column: Int32) -> Data? {
        guard sqlite3_column_type(stmt, column) == SQLITE_BLOB else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, column))
        guard count > 0, let ptr = sqlite3_column_blob(stmt, column) else { return nil }
        return Data(bytes: ptr, count: count)
    }

    // MARK: - SQLite

    /// `file:` URI of `path`: the characters with a meaning in a URI are escaped.
    static func readOnlyURI(path: String) -> String {
        var escaped = ""
        for scalar in path.unicodeScalars {
            switch scalar {
            case "%": escaped += "%25"
            case "?": escaped += "%3F"
            case "#": escaped += "%23"
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return "file:\(escaped)?mode=ro"
    }

    private func open() throws(ChatDBError) -> OpaquePointer {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        let rc = sqlite3_open_v2(Self.readOnlyURI(path: path), &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            throw error(rc)
        }
        sqlite3_busy_timeout(db, 1000)
        sqlite3_exec(db, "PRAGMA query_only = 1", nil, nil, nil)
        return db
    }

    private func prepare(_ db: OpaquePointer, _ sql: String) throws(ChatDBError) -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            throw error(rc)
        }
        return stmt
    }

    /// SQLite's open failures (`CANTOPEN`, `AUTH`, `PERM`) are `.noAccess` only when the main
    /// file itself refuses a plain read open with `EPERM` (TCC: no Full Disk Access) or
    /// `EACCES` (mode bits). A WAL database without its `-wal` file, a missing file or any
    /// other cause is `.unreadable("cannot_open")`, so the user is never told to grant an
    /// access they already gave. Other codes carry SQLite's fixed text for the code (never a
    /// message from the database).
    func error(_ rc: Int32) -> ChatDBError {
        Self.error(rc, mainFileErrno: Self.readOpenErrno(path))
    }

    static func error(_ rc: Int32, mainFileErrno: Int32?) -> ChatDBError {
        switch rc & 0xFF {
        case SQLITE_CANTOPEN, SQLITE_AUTH, SQLITE_PERM:
            if let e = mainFileErrno, e == EPERM || e == EACCES { return .noAccess }
            return .unreadable("cannot_open")
        default:
            return .unreadable(String(cString: sqlite3_errstr(rc)))
        }
    }

    /// `errno` of `open(path, O_RDONLY)`, `nil` when it opens. Read only, closed at once.
    static func readOpenErrno(_ path: String) -> Int32? {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        if fd >= 0 {
            close(fd)
            return nil
        }
        return errno
    }
}
