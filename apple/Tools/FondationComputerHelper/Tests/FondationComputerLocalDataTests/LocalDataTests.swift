import ComputerHelperCore
import Foundation
import SQLite3
import Testing

@testable import FondationComputerLocalData

/// A fake `~/Library/Mail` with the columns of Mail's index that the reader uses.
private struct FakeMail {
    let root: String

    init() throws {
        root = NSTemporaryDirectory() + "fake-mail-\(UUID().uuidString)"
        let data = root + "/V10/MailData"
        try FileManager.default.createDirectory(atPath: data, withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open(data + "/Envelope Index", &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, sender INTEGER, subject_prefix TEXT, subject INTEGER,
              summary INTEGER, date_received INTEGER, mailbox INTEGER, read INTEGER, flagged INTEGER, deleted INTEGER,
              global_message_id INTEGER);
            CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
            CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
            CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT, unread_count INTEGER);
            CREATE TABLE summaries (ROWID INTEGER PRIMARY KEY, summary TEXT);
            CREATE TABLE labels (message_id INTEGER, mailbox_id INTEGER);
            CREATE TABLE recipients (ROWID INTEGER PRIMARY KEY, message INTEGER, address INTEGER, type INTEGER, position INTEGER);
            INSERT INTO mailboxes VALUES (1, 'imap://ACC1/INBOX', 2), (2, 'imap://ACC1/%5BGmail%5D/All%20Mail', 0),
              (3, 'imap://ACC1/%5BGmail%5D/Corbeille', 0), (4, 'imap://ACC1/%5BGmail%5D/Messages%20envoy%C3%A9s', 0);
            INSERT INTO addresses VALUES (1, 'marc@example.com', 'Marc Dupont'), (2, 'news@shop.example', ''),
              (3, 'me@example.com', 'Me');
            INSERT INTO subjects VALUES (1, 'Thursday meeting'), (2, 'Sale 50%'), (3, 'Old thing');
            INSERT INTO summaries VALUES (1, 'Does   Thursday 14:00 work for you?');
            INSERT INTO messages VALUES
              (93968, 1, 'Re: ', 1, 1, 1800000000, 1, 0, 1, 0, 77),
              (93969, 1, NULL, 1, 1, 1800000000, 2, 0, 1, 0, 77),
              (93970, 2, NULL, 2, NULL, 1799990000, 1, 1, 0, 0, 78),
              (93971, 2, NULL, 3, NULL, 1799980000, 3, 0, 0, 0, 79),
              (93972, 3, NULL, 1, NULL, 1799970000, 4, 1, 0, 0, 80),
              (93973, 2, NULL, 3, NULL, 1799960000, 1, 0, 0, 1, 81),
              (93974, 1, NULL, 3, NULL, 1799994000, 2, 1, 0, 0, 82);
            INSERT INTO labels VALUES (93974, 1);
            INSERT INTO recipients VALUES (1, 93968, 3, 0, 0), (2, 93968, 2, 1, 0);
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    var reader: MailIndexReader { MailIndexReader(mailRoot: root) }

    /// Writes `<id>.emlx` where Mail puts it for the INBOX of ACC1.
    func writeMessage(id: Int64, _ rfc822: String) throws {
        let digits = String(String(id / 1000).reversed()).map(String.init).joined(separator: "/")
        let dir = root + "/V10/ACC1/INBOX.mbox/STORE-UUID/Data/\(digits)/Messages"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let body = Data(rfc822.utf8)
        var file = Data("\(body.count)\n".utf8)
        file.append(body)
        file.append(Data("<?xml version=\"1.0\"?><plist><dict/></plist>".utf8))
        try file.write(to: URL(fileURLWithPath: dir + "/\(id).emlx"))
    }
}

@Suite struct MailIndexReaderTests {
    @Test func listsTheInboxNewestFirstWithoutDuplicatesOrDeleted() throws {
        let m = try FakeMail()
        let r = try m.reader.list(scope: .inbox, unreadOnly: false, sinceMs: nil, query: nil, limit: 20)
        // 93974 lives in All Mail and is in the inbox through a Gmail label.
        #expect(r.mails.map(\.id) == [93968, 93974, 93970])
        #expect(r.mails[1].mailbox == "INBOX")
        let first = r.mails[0]
        #expect(first.from == "Marc Dupont <marc@example.com>")
        #expect(first.subject == "Re: Thursday meeting")
        #expect(first.dateMs == 1_800_000_000_000)
        #expect(first.unread && first.flagged)
        #expect(first.mailbox == "INBOX")
        #expect(first.snippet == "Does Thursday 14:00 work for you?")
        #expect(r.mails[2].from == "news@shop.example")
        #expect(r.unreadInInbox == 2)
    }

    @Test func allSkipsTrashAndSentMatchesFrenchNames() throws {
        let m = try FakeMail()
        let all = try m.reader.list(scope: .all, unreadOnly: false, sinceMs: nil, query: nil, limit: 20)
        // 93969 is the same mail as 93968 (Gmail label): once. 93971 is in Corbeille.
        #expect(all.mails.map(\.id) == [93968, 93974, 93970, 93972])
        let sent = try m.reader.list(scope: .sent, unreadOnly: false, sinceMs: nil, query: nil, limit: 20)
        #expect(sent.mails.map(\.id) == [93972])
        #expect(sent.mails[0].mailbox == "[Gmail]/Messages envoyés")
    }

    @Test func filtersUnreadSinceAndQuery() throws {
        let m = try FakeMail()
        let unread = try m.reader.list(scope: .all, unreadOnly: true, sinceMs: nil, query: nil, limit: 20)
        #expect(unread.mails.map(\.id) == [93968])
        let since = try m.reader.list(scope: .all, unreadOnly: false, sinceMs: 1_799_995_000_000, query: nil, limit: 20)
        #expect(since.mails.map(\.id) == [93968])
        let q = try m.reader.list(scope: .all, unreadOnly: false, sinceMs: nil, query: "50%", limit: 20)
        #expect(q.mails.map(\.id) == [93970])
        let byName = try m.reader.list(scope: .all, unreadOnly: false, sinceMs: nil, query: "dupont", limit: 20)
        #expect(byName.mails.map(\.id) == [93968, 93974])
    }

    @Test func readsTheMessageFile() throws {
        let m = try FakeMail()
        try m.writeMessage(id: 93968, """
            From: Marc <marc@example.com>\r
            Subject: =?utf-8?Q?R=C3=A9union?=\r
            Content-Type: multipart/mixed; boundary="XX"\r
            \r
            preamble\r
            --XX\r
            Content-Type: multipart/alternative; boundary="YY"\r
            \r
            --YY\r
            Content-Type: text/plain; charset=utf-8\r
            Content-Transfer-Encoding: quoted-printable\r
            \r
            Jeudi 14h me va tr=C3=A8s bien.=\r
             Je prends le deck.\r
            --YY\r
            Content-Type: text/html\r
            \r
            <p>HTML version</p>\r
            --YY--\r
            --XX\r
            Content-Type: application/pdf; name="deck.pdf"\r
            Content-Disposition: attachment; filename="deck.pdf"\r
            Content-Transfer-Encoding: base64\r
            \r
            JVBERi0=\r
            --XX--\r
            """)
        let msg = try m.reader.read(id: 93968, maxChars: 8000)
        #expect(msg.body == "Jeudi 14h me va très bien. Je prends le deck.")
        #expect(msg.attachments == ["deck.pdf"])
        #expect(msg.to == ["Me <me@example.com>"])
        #expect(msg.cc == ["news@shop.example"])
        #expect(msg.downloaded)
        #expect(!msg.truncated)
    }

    @Test func fallsBackToMailsPreviewWithoutAFile() throws {
        let m = try FakeMail()
        let msg = try m.reader.read(id: 93969, maxChars: 8000)
        #expect(msg.body == "Does   Thursday 14:00 work for you?")
        #expect(!msg.downloaded)
        #expect(throws: MailError.notFound) { try m.reader.read(id: 1, maxChars: 100) }
    }

    @Test func statusSaysWhenThereIsNoMail() {
        let r = MailIndexReader(mailRoot: NSTemporaryDirectory() + "nothing-\(UUID().uuidString)")
        #expect(r.status() == "no_mail")
        #expect(throws: MailError.noMail) {
            try r.list(scope: .inbox, unreadOnly: false, sinceMs: nil, query: nil, limit: 5)
        }
    }

    @Test func messageFileFollowsMailsLayout() throws {
        let m = try FakeMail()
        try m.writeMessage(id: 512, "Subject: x\n\nsmall id")
        try FileManager.default.moveItem(
            atPath: m.root + "/V10/ACC1/INBOX.mbox/STORE-UUID/Data/0/Messages",
            toPath: m.root + "/V10/ACC1/INBOX.mbox/STORE-UUID/Data/Messages")
        #expect(m.reader.messageFile(id: 512, mailboxURL: "imap://ACC1/INBOX")?.hasSuffix("/Data/Messages/512.emlx") == true)
        #expect(MailIndexReader.urlParts("imap://ACC1/%5BGmail%5D/All%20Mail")?.path == ["[Gmail]", "All Mail"])
    }
}

@Suite struct EmlxMessageTests {
    @Test func htmlOnlyBecomesText() {
        let raw = "Content-Type: text/html; charset=iso-8859-1\n\n<html><head><style>p{}</style></head><body><p>Caf\u{E9} &amp; cr&egrave;me</p><br>Ligne&nbsp;2<ul><li>un</li></ul></body></html>"
        let bytes = Array(raw.data(using: .isoLatin1)!)
        let m = EmlxMessage.parse(message: bytes)
        #expect(m?.text == "Café & crème\n\nLigne 2\n• un")
    }

    @Test func base64Utf8Body() {
        let b64 = Data("Bonjour à tous".utf8).base64EncodedString()
        let raw = "Content-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: base64\n\n\(b64)\n"
        #expect(EmlxMessage.parse(message: Array(raw.utf8))?.text == "Bonjour à tous")
    }

    @Test func encodedWords() {
        #expect(EncodedWords.decode("=?utf-8?B?UsOpdW5pb24=?= =?utf-8?Q?_demain?=") == "Réunion demain")
        #expect(EncodedWords.decode("plain") == "plain")
    }

    @Test func bareMessageWithoutCountLine() {
        let m = EmlxMessage.parse(emlx: Data("Subject: hi\n\nHello there\n".utf8))
        #expect(m?.text == "Hello there")
    }
}

@Suite struct LocalDataRequestsTests {
    @Test func onlyTheDaemonMayAsk() async {
        let handler = LocalDataRequests().routerHandler
        let bot = RequestRouter.ExtraContext(fromDaemon: false, stopped: false)
        #expect(await handler(LocalDataRequests.mailList, .emptyObject, bot) == .failure(.permissionMissing, "daemon_only"))
        #expect(await handler("imessage_poll", .emptyObject, bot) == nil)
    }

    @Test func mailListOverTheFakeIndex() async throws {
        let m = try FakeMail()
        let requests = LocalDataRequests(mail: m.reader)
        let reply = await requests.handle(
            tool: LocalDataRequests.mailList, args: .object(["scope": .string("inbox"), "limit": .int(1)]))
        guard case .ok(let value) = reply, case .array(let mails)? = value["mails"] else {
            Issue.record("unexpected \(reply)")
            return
        }
        #expect(mails.count == 1)
        #expect(mails[0]["subject"]?.stringValue == "Re: Thursday meeting")
        let missing = await requests.handle(tool: LocalDataRequests.mailRead, args: .object(["id": .int(5)]))
        #expect(missing == .failure(.invalidArgs, "not_found"))
    }

    @Test func chainAsksTheSecondOnlyWhenTheFirstPasses() async {
        let first: RequestRouter.ExtraHandler = { tool, _, _ in tool == "a" ? .ok(.string("first")) : nil }
        let second: RequestRouter.ExtraHandler = { _, _, _ in .ok(.string("second")) }
        let chained = LocalDataRequests.chain(first, second)
        let ctx = RequestRouter.ExtraContext(fromDaemon: true, stopped: false)
        #expect(await chained("a", .null, ctx) == .ok(.string("first")))
        #expect(await chained("b", .null, ctx) == .ok(.string("second")))
    }
}

