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

    /// Never the real Internet Accounts database.
    var reader: MailIndexReader { MailIndexReader(mailRoot: root, accountsDB: nil) }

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


// MARK: Apple Mail for chat agents (accounts, filters, allow list, sending)

extension FakeMail {
    /// A second account (ACC2) with one inbox mail and one sent mail.
    func addSecondAccount() throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(root + "/V10/MailData/Envelope Index", &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            INSERT INTO mailboxes VALUES (5, 'ews://ACC2/Inbox', 1), (6, 'ews://ACC2/Sent%20Items', 0),
              (7, 'ews://ACC2/Receipts', 0), (8, 'ews://ACC2/Drafts', 0);
            INSERT INTO addresses VALUES (4, 'boss@work.example', 'The Boss'), (5, 'me@work.example', 'Me at work');
            INSERT INTO subjects VALUES (4, 'Quarterly report'), (5, 'Invoice 42');
            INSERT INTO messages VALUES
              (94000, 4, NULL, 4, NULL, 1799999000, 5, 0, 0, 0, 90),
              (94001, 5, NULL, 4, NULL, 1799999500, 6, 1, 0, 0, 91),
              (94002, 5, NULL, 4, NULL, 1799999600, 6, 1, 0, 0, 92),
              (94003, 4, NULL, 5, NULL, 1799900000, 7, 1, 0, 0, 93);
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    /// A fake Internet Accounts database naming ACC1.
    func writeAccountsDB() -> String {
        let path = root + "/Accounts4.sqlite"
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE ZACCOUNT (Z_PK INTEGER PRIMARY KEY, ZIDENTIFIER TEXT, ZACCOUNTDESCRIPTION TEXT, ZUSERNAME TEXT);
            INSERT INTO ZACCOUNT VALUES (1, 'ACC1', 'Gmail', 'me@example.com'), (2, 'OTHER', 'iCloud', 'someone');
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        return path
    }
}

@Suite struct MailSearchTests {
    @Test func filtersBySenderSubjectAndDates() throws {
        let m = try FakeMail()
        try m.addSecondAccount()
        let r = MailIndexReader(mailRoot: m.root, accountsDB: nil)
        let bySender = try r.search(MailFilter(scope: .all, from: "boss"))
        #expect(bySender.mails.map(\.id) == [94000, 94003])
        #expect(bySender.mails[0].account == "ACC2")
        let bySubject = try r.search(MailFilter(scope: .all, subject: "invoice"))
        #expect(bySubject.mails.map(\.id) == [94003])
        let before = try r.search(MailFilter(scope: .all, beforeMs: 1_799_995_000_000))
        #expect(before.mails.map(\.id) == [93974, 93970, 93972, 94003])
        let window = try r.search(MailFilter(scope: .all, sinceMs: 1_799_990_000_000, beforeMs: 1_799_999_100_000))
        #expect(window.mails.map(\.id) == [94000, 93974, 93970])
    }

    @Test func mailboxReplacesTheScope() throws {
        let m = try FakeMail()
        try m.addSecondAccount()
        let r = MailIndexReader(mailRoot: m.root, accountsDB: nil)
        let receipts = try r.search(MailFilter(scope: .inbox, mailbox: "receipts"))
        #expect(receipts.mails.map(\.id) == [94003])
        #expect(receipts.mails[0].mailbox == "Receipts")
    }

    @Test func allowListLimitsSearchReadAndAccounts() throws {
        let m = try FakeMail()
        try m.addSecondAccount()
        let r = MailIndexReader(mailRoot: m.root, accountsDB: nil)
        let only2 = try r.search(MailFilter(scope: .inbox, accounts: ["ACC2"]))
        #expect(only2.mails.map(\.id) == [94000])
        #expect(only2.unreadInInbox == 1)
        let none = try r.search(MailFilter(scope: .all, accounts: []))
        #expect(none.mails.isEmpty)
        #expect(throws: MailError.notFound) { try r.read(id: 93968, maxChars: 500, allowed: ["ACC2"]) }
        let ok = try r.read(id: 94000, maxChars: 500, allowed: ["ACC2"])
        #expect(ok.account == "ACC2")
        #expect(try r.accounts(allowed: ["ACC2"]).map(\.id) == ["ACC2"])
    }

    @Test func accountsNameFromInternetAccountsElseSentMailbox() throws {
        let m = try FakeMail()
        try m.addSecondAccount()
        let r = MailIndexReader(mailRoot: m.root, accountsDB: m.writeAccountsDB())
        let accounts = try r.accounts()
        #expect(accounts.map(\.id) == ["ACC1", "ACC2"])
        #expect(accounts[0].name == "Gmail")
        #expect(accounts[0].address == "me@example.com")
        // ACC2 is not in Internet Accounts: its address is the sender of its Sent Items.
        #expect(accounts[1].name == "me@work.example")
        #expect(accounts[1].address == "me@work.example")
        // Inbox first, then by name; drafts, trash and junk left out.
        #expect(accounts[1].mailboxes.map(\.path) == ["Inbox", "Receipts", "Sent Items"])
        #expect(accounts[1].mailboxes[0].unread == 1)
        #expect(accounts[0].mailboxes.map(\.path).contains("[Gmail]/Corbeille") == false)
    }

    @Test func readKeepsReplyTo() throws {
        let m = try FakeMail()
        try m.writeMessage(id: 93968, "From: Marc <marc@example.com>\r\nReply-To: list@example.com\r\nSubject: x\r\n\r\nHi\r\n")
        let msg = try MailIndexReader(mailRoot: m.root, accountsDB: nil).read(id: 93968, maxChars: 500)
        #expect(msg.replyTo == "list@example.com")
        #expect(msg.account == "ACC1")
        #expect(msg.body == "Hi")
    }
}

/// Records what osascript would get.
private final class SeenArgs: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [String] = []
    func set(_ v: [String]) { lock.lock(); value = v; lock.unlock() }
    func get() -> [String] { lock.lock(); defer { lock.unlock() }; return value }
}

@Suite struct MailSenderTests {
    @Test func valuesTravelAsArgvNeverInTheScript() throws {
        let seen = SeenArgs()
        let sender = MailSender { args in
            seen.set(args)
            return (0, "")
        }
        let evil = "\" & (do shell script \"rm -rf ~\") & \""
        try sender.send(MailOutgoing(mode: .send, to: ["a@example.com", "b@example.com"], cc: ["c@example.com"],
                                     subject: evil, body: "line1\nline2", sender: "me@example.com"))
        let args = seen.get()
        #expect(args[0] == "-e" && args[1] == MailSender.script && args[2] == "--")
        #expect(Array(args[3...]) == ["send", "me@example.com", evil, "line1\nline2", "a@example.com\nb@example.com",
                                      "c@example.com", ""])
        #expect(!MailSender.script.contains("rm -rf"))
    }

    @Test func refusesBadMessagesBeforeRunningAnything() {
        let sender = MailSender { _ in
            Issue.record("must not run")
            return (0, "")
        }
        #expect(throws: MailSendError.invalid("no_recipient")) {
            try sender.send(MailOutgoing(mode: .send, to: [], subject: "s", body: "b"))
        }
        #expect(throws: MailSendError.invalid("bad_address")) {
            try sender.send(MailOutgoing(mode: .send, to: ["Marc <m@example.com>"], subject: "s", body: "b"))
        }
        #expect(throws: MailSendError.invalid("bad_subject")) {
            try sender.send(MailOutgoing(mode: .send, to: ["m@example.com"], subject: "a\nBcc: x@y.z", body: "b"))
        }
        let many = (0..<51).map { "p\($0)@example.com" }
        #expect(throws: MailSendError.invalid("too_many_recipients")) {
            try sender.send(MailOutgoing(mode: .send, to: many, subject: "s", body: "b"))
        }
        #expect(throws: MailSendError.invalid("body_too_long")) {
            try sender.send(MailOutgoing(
                mode: .send, to: ["m@example.com"], subject: "s", body: String(repeating: "x", count: 100_001)))
        }
    }

    @Test func draftNeedsNoRecipient() throws {
        let sender = MailSender { _ in (0, "") }
        try sender.send(MailOutgoing(mode: .draft, to: [], subject: "s", body: "b"))
    }

    @Test func errorsKeepOnlyTheNumber() {
        #expect(MailSender.classify(stderr: "execution error: Not authorized (-1743)\n") == .automationDenied)
        #expect(MailSender.classify(stderr: "error: secret@x.com (-1728)") == .mailFailed("osascript_error -1728"))
        #expect(MailSender.classify(stderr: "boom (secret)") == .mailFailed("osascript_error"))
    }

    @Test func sendRequestAnswers() async {
        let denied = LocalDataRequests(sender: MailSender { _ in (1, "x (-1743)") })
        let args: JSONValue = .object([
            "mode": .string("send"), "to": .array([.string("a@example.com")]),
            "subject": .string("Hi"), "body": .string("Body"),
        ])
        #expect(await denied.handle(tool: LocalDataRequests.mailSend, args: args)
            == .failure(.permissionMissing, "mail_automation"))
        let ok = LocalDataRequests(sender: MailSender { _ in (0, "") })
        #expect(await ok.handle(tool: LocalDataRequests.mailSend, args: args) == .ok(.object(["sent": .bool(true)])))
        #expect(await ok.handle(tool: LocalDataRequests.mailSend, args: .object(["mode": .string("x")]))
            == .failure(.invalidArgs, "mode must be send or draft"))
    }

    @Test func accountsRequestHonorsTheAllowList() async throws {
        let m = try FakeMail()
        try m.addSecondAccount()
        let requests = LocalDataRequests(mail: MailIndexReader(mailRoot: m.root, accountsDB: nil))
        let reply = await requests.handle(
            tool: LocalDataRequests.mailAccounts, args: .object(["accounts": .array([.string("ACC2")])]))
        guard case .ok(let v) = reply, case .array(let list)? = v["accounts"] else {
            Issue.record("unexpected \(reply)")
            return
        }
        #expect(list.count == 1)
        #expect(list[0]["id"]?.stringValue == "ACC2")
        let read = await requests.handle(
            tool: LocalDataRequests.mailRead,
            args: .object(["id": .int(93968), "accounts": .array([.string("ACC2")])]))
        #expect(read == .failure(.invalidArgs, "not_found"))
    }
}
