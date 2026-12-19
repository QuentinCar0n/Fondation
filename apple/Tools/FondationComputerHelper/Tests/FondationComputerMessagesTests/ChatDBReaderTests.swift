import Foundation
import SQLite3
import Testing

@testable import FondationComputerMessages

/// A throwaway `chat.db` with the columns the reader uses (same names and types as Messages),
/// in WAL mode like the real one. Tests never open `ChatDBReader.defaultPath`.
final class FixtureDB {
    let dir: URL
    let path: String
    private var db: OpaquePointer?

    static let schema = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE handle (ROWID INTEGER PRIMARY KEY AUTOINCREMENT UNIQUE, id TEXT NOT NULL, \
        country TEXT, service TEXT NOT NULL, uncanonicalized_id TEXT, person_centric_id TEXT);
        CREATE TABLE chat (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, guid TEXT UNIQUE NOT NULL, \
        style INTEGER, state INTEGER, account_id TEXT, chat_identifier TEXT, service_name TEXT);
        CREATE TABLE message (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, guid TEXT UNIQUE NOT NULL, \
        text TEXT, replace INTEGER DEFAULT 0, service_center TEXT, handle_id INTEGER DEFAULT 0, \
        subject TEXT, attributedBody BLOB, version INTEGER DEFAULT 0, type INTEGER DEFAULT 0, \
        service TEXT, date INTEGER, is_from_me INTEGER DEFAULT 0, item_type INTEGER DEFAULT 0, \
        associated_message_type INTEGER DEFAULT 0, associated_message_guid TEXT);
        CREATE TABLE chat_message_join (chat_id INTEGER REFERENCES chat (ROWID) ON DELETE CASCADE, \
        message_id INTEGER REFERENCES message (ROWID) ON DELETE CASCADE, message_date INTEGER DEFAULT 0, \
        PRIMARY KEY (chat_id, message_id));
        INSERT INTO handle (ROWID, id, service) VALUES (1, '+33612345678', 'iMessage');
        INSERT INTO handle (ROWID, id, service) VALUES (2, 'friend@example.com', 'iMessage');
        INSERT INTO chat (ROWID, guid, style, service_name) VALUES (1, 'iMessage;-;+33612345678', 45, 'iMessage');
        INSERT INTO chat (ROWID, guid, style, service_name) VALUES (2, 'iMessage;+;chat123', 43, 'iMessage');
        INSERT INTO chat (ROWID, guid, style, service_name) VALUES (3, 'SMS;-;+33612345678', 45, 'SMS');
        """

    init() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatdb-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("chat.db").path
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw FixtureError.sql("open") }
        try exec(Self.schema)
    }

    deinit {
        sqlite3_close_v2(db)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        try? FileManager.default.removeItem(at: dir)
    }

    enum FixtureError: Error { case sql(String) }

    func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw FixtureError.sql(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Inserts one message (and its chat join when `chat` is set).
    @discardableResult
    func insert(
        rowid: Int64, text: String? = "hello", body: Data? = nil, handle: Int64 = 1, chat: Int64? = 1,
        fromMe: Bool = false, service: String = "iMessage", date: Int64 = 786_000_000_000_000_000,
        itemType: Int64 = 0, associated: Int64 = 0
    ) throws -> Int64 {
        var stmt: OpaquePointer?
        let sql = """
            INSERT INTO message (ROWID, guid, text, attributedBody, handle_id, service, date, \
            is_from_me, item_type, associated_message_type) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw FixtureError.sql("prep") }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_int64(stmt, 1, rowid)
        sqlite3_bind_text(stmt, 2, "guid-\(rowid)", -1, transient)
        if let text { sqlite3_bind_text(stmt, 3, text, -1, transient) } else { sqlite3_bind_null(stmt, 3) }
        if let body {
            _ = body.withUnsafeBytes { sqlite3_bind_blob(stmt, 4, $0.baseAddress, Int32(body.count), transient) }
        } else {
            sqlite3_bind_null(stmt, 4)
        }
        sqlite3_bind_int64(stmt, 5, handle)
        sqlite3_bind_text(stmt, 6, service, -1, transient)
        sqlite3_bind_int64(stmt, 7, date)
        sqlite3_bind_int64(stmt, 8, fromMe ? 1 : 0)
        sqlite3_bind_int64(stmt, 9, itemType)
        sqlite3_bind_int64(stmt, 10, associated)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw FixtureError.sql(String(cString: sqlite3_errmsg(db))) }
        if let chat { try exec("INSERT INTO chat_message_join (chat_id, message_id) VALUES (\(chat), \(rowid))") }
        return rowid
    }

    func reader() -> ChatDBReader { ChatDBReader(path: path) }
}

func sha(_ path: String) -> Data? { FileManager.default.contents(atPath: path) }

struct ChatDBReaderTests {
    @Test func initReturnsMaxRowidWithoutRows() throws {
        let f = try FixtureDB()
        for r in 1...3 { try f.insert(rowid: Int64(r)) }
        let out = try f.reader().poll(afterRowid: nil, limit: 200)
        #expect(out.rows.isEmpty)
        #expect(out.maxRowid == 3)
    }

    @Test func emptyDatabaseInitIsZero() throws {
        let f = try FixtureDB()
        let id = ChatDBReader.fileIdentity(f.path)
        #expect(try f.reader().poll(afterRowid: nil, limit: 200)
            == IMessagePollResult(maxRowid: 0, rows: [], dbMaxRowid: 0, dbId: id))
        #expect(try f.reader().poll(afterRowid: 7, limit: 200)
            == IMessagePollResult(maxRowid: 7, rows: [], dbMaxRowid: 0, dbId: id))
    }

    @Test func rowsAfterCursorInOrder() throws {
        let f = try FixtureDB()
        for r in 1...3 { try f.insert(rowid: Int64(r), text: "m\(r)") }
        let out = try f.reader().poll(afterRowid: 1, limit: 200)
        #expect(out.rows.map(\.rowid) == [2, 3])
        #expect(out.rows.map(\.text) == ["m2", "m3"])
        #expect(out.maxRowid == 3)
        let first = try #require(out.rows.first)
        #expect(first == IMessageRow(
            rowid: 2, guid: "guid-2", handle: "+33612345678", chatGuid: "iMessage;-;+33612345678",
            isGroup: false, isFromMe: false, service: "iMessage", text: "m2",
            dateMs: 786_000_000_000 + 978_307_200_000))
    }

    @Test func limitIsHonouredAndBounded() throws {
        let f = try FixtureDB()
        for r in 1...600 { try f.insert(rowid: Int64(r)) }
        let two = try f.reader().poll(afterRowid: 0, limit: 2)
        #expect(two.rows.map(\.rowid) == [1, 2])
        #expect(two.maxRowid == 2)
        #expect(try f.reader().poll(afterRowid: 0, limit: 10_000).rows.count == ChatDBReader.maxLimit)
        #expect(try f.reader().poll(afterRowid: 0, limit: 0).rows.count == 1)
        #expect(try f.reader().poll(afterRowid: 0, limit: -5).rows.count == 1)
    }

    @Test func attributedBodyUsedWhenTextIsNull() throws {
        let f = try FixtureDB()
        try f.insert(rowid: 1, text: nil, body: blob("hi"))
        try f.insert(rowid: 2, text: "", body: blob("from body"))
        try f.insert(rowid: 3, text: nil, body: nil)
        try f.insert(rowid: 4, text: nil, body: Data([1, 2, 3]))
        let out = try f.reader().poll(afterRowid: 0, limit: 10)
        #expect(out.rows.map(\.text) == ["hi", "from body", nil, nil])
    }

    /// A photo alone is U+FFFC: no text (plan decision 1). A caption keeps its words.
    @Test func attachmentPlaceholdersAreRemoved() throws {
        let f = try FixtureDB()
        try f.insert(rowid: 1, text: "\u{FFFC}")
        try f.insert(rowid: 2, text: "\u{FFFC}look at this")
        let out = try f.reader().poll(afterRowid: 0, limit: 10)
        #expect(out.rows.map(\.text) == [nil, "look at this"])
    }

    @Test func fromMeGroupAndServiceAreReported() throws {
        let f = try FixtureDB()
        try f.insert(rowid: 1, fromMe: true)
        try f.insert(rowid: 2, handle: 2, chat: 2)
        try f.insert(rowid: 3, chat: 3, service: "SMS")
        try f.insert(rowid: 4, chat: nil)
        let rows = try f.reader().poll(afterRowid: 0, limit: 10).rows
        #expect(rows.map(\.isFromMe) == [true, false, false, false])
        // Only style 45 is 1:1; a message with no chat counts as a group (fail closed).
        #expect(rows.map(\.isGroup) == [false, true, false, true])
        #expect(rows.map(\.service) == ["iMessage", "iMessage", "SMS", "iMessage"])
        #expect(rows[1].handle == "friend@example.com")
        #expect(rows[3].chatGuid == nil)
    }

    @Test func tapbacksAndSystemRowsAreExcluded() throws {
        let f = try FixtureDB()
        try f.insert(rowid: 1)
        try f.insert(rowid: 2, associated: 2000)
        try f.insert(rowid: 3, itemType: 1)
        try f.insert(rowid: 4)
        try f.insert(rowid: 5, associated: 3001)
        let out = try f.reader().poll(afterRowid: 0, limit: 10)
        #expect(out.rows.map(\.rowid) == [1, 4])
        #expect(out.maxRowid == 5)
    }

    @Test func messageInTwoChatsComesOnce() throws {
        let f = try FixtureDB()
        try f.insert(rowid: 1)
        try f.exec("INSERT INTO chat_message_join (chat_id, message_id) VALUES (2, 1)")
        #expect(try f.reader().poll(afterRowid: 0, limit: 10).rows.map(\.rowid) == [1])
    }

    /// A message linked to a group and to a 1:1 chat is a group, whatever the join order
    /// (review minor 6): the reply would reach the group.
    @Test func messageInAGroupAndA1to1ChatIsAGroup() throws {
        let f = try FixtureDB()
        // Joined to the 1:1 chat first (lower chat id), then to the group.
        try f.insert(rowid: 1, chat: 1)
        try f.exec("INSERT INTO chat_message_join (chat_id, message_id) VALUES (2, 1)")
        // Joined to the group first, then to the 1:1 chat.
        try f.insert(rowid: 2, chat: 2)
        try f.exec("INSERT INTO chat_message_join (chat_id, message_id) VALUES (1, 2)")
        // A 1:1 message alone stays 1:1.
        try f.insert(rowid: 3, chat: 1)
        let rows = try f.reader().poll(afterRowid: 0, limit: 10).rows
        #expect(rows.map(\.rowid) == [1, 2, 3])
        #expect(rows.map(\.isGroup) == [true, true, false])
        #expect(rows[0].chatGuid == "iMessage;+;chat123")
    }

    /// The cursor form carries the real MAX(ROWID) and the file identity (review Important 1).
    @Test func pollReportsDbMaxRowidAndIdentity() throws {
        let f = try FixtureDB()
        for r in 1...5 { try f.insert(rowid: Int64(r)) }
        let reader = f.reader()
        let after = try reader.poll(afterRowid: 2, limit: 1)
        #expect(after.maxRowid == 3)
        #expect(after.dbMaxRowid == 5)
        // A cursor above the base: nothing read, maxRowid keeps its meaning, dbMaxRowid shows it.
        let above = try reader.poll(afterRowid: 500, limit: 10)
        #expect(above.maxRowid == 500)
        #expect(above.dbMaxRowid == 5)
        #expect(above.rows.isEmpty)
        let id = try #require(after.dbId)
        #expect(try reader.poll(afterRowid: nil, limit: 10).dbId == id)

        // The same path, recreated: a new identity.
        let g = try FixtureDB()
        try g.insert(rowid: 1)
        #expect(try g.reader().poll(afterRowid: nil, limit: 10).dbId != id)
        #expect(ChatDBReader.fileIdentity(f.path + "-missing") == nil)
    }

    @Test func dateConvertedToUnixMs() throws {
        let f = try FixtureDB()
        try f.insert(rowid: 1, date: 786_000_000_000_000_000)
        // Rows from old macOS store seconds since 2001.
        try f.insert(rowid: 2, date: 786_000_000)
        let rows = try f.reader().poll(afterRowid: 0, limit: 10).rows
        let expected: Int64 = 786_000_000_000 + 978_307_200_000
        #expect(rows.map(\.dateMs) == [expected, expected])
    }

    @Test func rowWrittenAfterOpenIsSeen() throws {
        let f = try FixtureDB()
        try f.insert(rowid: 1)
        let reader = f.reader()
        #expect(try reader.poll(afterRowid: nil, limit: 10).maxRowid == 1)
        // Written by the fixture's own WAL connection, never checkpointed.
        try f.insert(rowid: 2, text: "new")
        let out = try reader.poll(afterRowid: 1, limit: 10)
        #expect(out.rows.map(\.text) == ["new"])
    }

    /// The reader never writes: the database file is byte for byte the same after polls, and
    /// a write through the reader's flags is refused by SQLite.
    @Test func readerNeverWrites() throws {
        let f = try FixtureDB()
        try f.insert(rowid: 1)
        try f.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        let before = sha(f.path)
        _ = try f.reader().poll(afterRowid: nil, limit: 10)
        _ = try f.reader().poll(afterRowid: 0, limit: 10)
        #expect(sha(f.path) == before)

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        #expect(sqlite3_open_v2(ChatDBReader.readOnlyURI(path: f.path), &db, flags, nil) == SQLITE_OK)
        defer { sqlite3_close_v2(db) }
        let rc = sqlite3_exec(db, "DELETE FROM message", nil, nil, nil)
        #expect(rc == SQLITE_READONLY)
    }

    @Test func uriEscapesSpecialCharacters() {
        #expect(ChatDBReader.readOnlyURI(path: "/a b/c?d#e%f.db") == "file:/a b/c%3Fd%23e%25f.db?mode=ro")
    }

    @Test func unreadableFileIsNoAccess() throws {
        let f = try FixtureDB()
        try f.insert(rowid: 1)
        try f.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: f.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path) }
        #expect(throws: ChatDBError.noAccess) { try f.reader().poll(afterRowid: nil, limit: 10) }
        #expect(throws: ChatDBError.noAccess) { try f.reader().poll(afterRowid: 0, limit: 10) }
    }

    /// A missing file is not a missing permission.
    @Test func missingFileIsUnreadableNotNoAccess() {
        let reader = ChatDBReader(path: NSTemporaryDirectory() + "no-such-\(UUID().uuidString)/chat.db")
        #expect(throws: ChatDBError.unreadable("cannot_open")) { try reader.poll(afterRowid: nil, limit: 10) }
    }

    /// Review Minor 1: a WAL database copied without its `-wal` file cannot be opened read
    /// only (SQLite cannot create the WAL), but the file is readable: not `.noAccess`.
    @Test func walDatabaseWithoutWalFileIsNotNoAccess() throws {
        let f = try FixtureDB()
        try f.insert(rowid: 1)
        try f.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        let copyDir = f.dir.appendingPathComponent("copy", isDirectory: true)
        try FileManager.default.createDirectory(at: copyDir, withIntermediateDirectories: true)
        let copy = copyDir.appendingPathComponent("chat.db").path
        try FileManager.default.copyItem(atPath: f.path, toPath: copy)
        #expect(!FileManager.default.fileExists(atPath: copy + "-wal"))
        let reader = ChatDBReader(path: copy)
        do {
            _ = try reader.poll(afterRowid: nil, limit: 10)
        } catch {
            #expect(error != .noAccess)
        }
    }

    /// Only EPERM (TCC) or EACCES on the main file mean "no access".
    @Test func openFailureMappingDependsOnTheMainFile() {
        #expect(ChatDBReader.error(SQLITE_CANTOPEN, mainFileErrno: EPERM) == .noAccess)
        #expect(ChatDBReader.error(SQLITE_CANTOPEN, mainFileErrno: EACCES) == .noAccess)
        #expect(ChatDBReader.error(SQLITE_AUTH, mainFileErrno: EPERM) == .noAccess)
        #expect(ChatDBReader.error(SQLITE_CANTOPEN, mainFileErrno: nil) == .unreadable("cannot_open"))
        #expect(ChatDBReader.error(SQLITE_CANTOPEN, mainFileErrno: ENOENT) == .unreadable("cannot_open"))
        #expect(ChatDBReader.error(SQLITE_PERM, mainFileErrno: nil) == .unreadable("cannot_open"))
        guard case .unreadable = ChatDBReader.error(SQLITE_CORRUPT, mainFileErrno: EPERM) else {
            Issue.record("corrupt is unreadable")
            return
        }
    }

    @Test func wrongSchemaIsUnreadable() throws {
        let f = try FixtureDB()
        try f.exec("DROP TABLE chat_message_join")
        #expect(throws: ChatDBError.self) { try f.reader().poll(afterRowid: 0, limit: 10) }
        do {
            _ = try f.reader().poll(afterRowid: 0, limit: 10)
        } catch {
            guard case .unreadable(let reason) = error else {
                Issue.record("expected unreadable, got \(error)")
                return
            }
            // SQLite's fixed text, never the statement or a value.
            #expect(!reason.contains("chat_message_join"))
        }
    }

    @Test func defaultPathIsUnderLibraryMessages() {
        #expect(ChatDBReader.defaultPath.hasSuffix("/Library/Messages/chat.db"))
    }
}
