import CryptoKit
import Foundation
import SwiftUI
import Testing
@testable import FondationKit

/// Approval codes: computed here from the keys, shown, and only those keys are signed.
@MainActor
@Suite struct AccountApprovalTests {
    // MARK: The code

    struct Vectors: Decodable {
        struct Version: Decodable { let version: Int, label: String, characters: Int, vectors: [Case] }
        struct Case: Decodable {
            let name, code: String
            let signPubB64URL, noisePubB64URL: String
            enum CodingKeys: String, CodingKey { case name, code, signPubB64URL = "sign_pub_b64url", noisePubB64URL = "noise_pub_b64url" }
        }
        let versions: [Version]
    }

    /// The file the Go and Rust tests read.
    @Test func codesMatchTheSharedVectors() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let file = root.appendingPathComponent("services/account/internal/certs/testdata/approval_code_vectors.json")
        let v = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
        var checked = 0
        for version in v.versions {
            for c in version.vectors {
                let sign = try #require(AccountB64.decode(c.signPubB64URL)), noise = try #require(AccountB64.decode(c.noisePubB64URL))
                let hash = AccountCerts.codeHash(version.label, signPub: sign, noisePub: noise)
                #expect(ApprovalCode.text(hash: hash, count: version.characters) == c.code, "\(version.version) \(c.name)")
                if version.version == 2 { #expect(AccountCerts.approvalCode(signPub: sign, noisePub: noise) == c.code, "\(c.name)") }
                checked += 1
            }
        }
        #expect(checked == 14)
    }

    @Test func typedCodesAcceptLowerCaseSpacesAndDashes() {
        let code = ApprovalCode.Typed.code("783A-MRRV-TGP8-1")
        for raw in ["783A-MRRV-TGP8-1", "783a mrrv tgp8 1", " 783amrrvtgp81\n", "783A\u{2013}MRRV\u{2013}TGP8\u{2013}1"] {
            #expect(ApprovalCode.typed(raw) == code, "\(raw)")
        }
        #expect(ApprovalCode.typed("qybe bvnm") == .short)
        // Letters outside the alphabet are not replaced by a digit that looks like them.
        for raw in ["", "783A-MRRV-TGP8", "783A-MRRV-TGP8-11", "783A-MRRV-TGP8-I", "783A-MRRV-TGP8-O", "783A.MRRV.TGP8.1"] {
            #expect(ApprovalCode.typed(raw) == .incomplete, "\(raw)")
        }
    }

    @Test func voiceOverReadsTheCodeInGroups() {
        #expect(ApprovalCode.spoken("783A-MRRV-TGP8-1") == "7 8 3 A, M R R V, T G P 8, 1")
        #expect(ApprovalCodeText.oneByOne(["783A", "MRRV", "TGP8", "1"]) == [["783A"], ["MRRV"], ["TGP8", "1"]], "no character alone")
        #expect(ApprovalCodeText.oneByOne(["120", "554"]) == [["120"], ["554"]])
        #expect(ApprovalCode.spoken(in: "Approve only if it shows code 783A-MRRV-TGP8-1.")
                == "Approve only if it shows code 7 8 3 A, M R R V, T G P 8, 1.")
        #expect(ApprovalCode.spoken(in: "Approve only if it shows code 120-554.") == "Approve only if it shows code 120-554.")
    }

    @Test func onlyAPrintedThirteenCharacterCodeIsShownFromTheDaemon() {
        #expect(ApprovalCode.printed("783A-MRRV-TGP8-1") == "783A-MRRV-TGP8-1")
        for raw: Any? in [nil, "QYBE-BVNM", "", 7, "783AMRRVTGP81"] { #expect(ApprovalCode.printed(raw) == nil) }
    }

    // MARK: Account service stand-in

    /// Answers for one host name; requests are kept. Suites run in parallel, each on its own host.
    final class Service: @unchecked Sendable {
        let host = "approval-\(UUID().uuidString.lowercased()).test"
        private let lock = NSLock()
        private var _devices: [[String: Any]] = []
        private var _machines: [[String: Any]] = []
        private var _link: [String: Any]?
        private var _sent: [(String, [String: Any])] = []
        private var _refuses: [[String: Any]]?
        let me: AccountDeviceKeys
        static let refusal = "The approval signature is not valid."

        init(me: AccountDeviceKeys) {
            self.me = me
            ApprovalStub.services.withLock { $0[host] = self }
        }

        var devices: [[String: Any]] { get { lock.withLock { _devices } } set { lock.withLock { _devices = newValue } } }
        var machines: [[String: Any]] { get { lock.withLock { _machines } } set { lock.withLock { _machines = newValue } } }
        var link: [String: Any]? { get { lock.withLock { _link } } set { lock.withLock { _link = newValue } } }
        /// Set: the next approval is refused, and these are the devices from then on.
        var refuses: [[String: Any]]? { get { lock.withLock { _refuses } } set { lock.withLock { _refuses = newValue } } }
        /// "POST /v1/..." with the decoded body, reads left out.
        var posts: [(String, [String: Any])] { lock.withLock { _sent.filter { $0.0.hasPrefix("POST") && !$0.0.hasSuffix("/name") } } }
        var paths: [String] { lock.withLock { _sent.map(\.0) } }

        func answer(_ method: String, _ path: String, _ body: Data) -> (Int, Any) {
            lock.withLock { _sent.append(("\(method) \(path)", (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:])) }
            switch path {
            case "/v1/auth/providers": return (200, ["email": true, "apple": true, "github": false, "passkey": true])
            case "/v1/account":
                return (200, ["id": "acct_\(host)", "display_name": "Ada", "email": "", "root_device_id": me.deviceID, "root_fingerprint": "",
                              "identities": [Any](), "device": ["id": me.deviceID, "status": "approved", "approval_code": "0000-0000", "approval_code_v2": "0000-0000-0000-0"]] as [String: Any])
            case "/v1/devices": return (200, ["devices": devices])
            case "/v1/hosts": return (200, ["hosts": [Any](), "host_limit": 10, "hosts_used": 0] as [String: Any])
            case "/v1/host-requests": return (200, ["requests": machines])
            default:
                if method == "POST", path.hasSuffix("/approve"), let next = refuses {
                    (devices, refuses) = (next, nil)
                    return (400, ["error": ["code": "invalid_cert", "message": Self.refusal]])
                }
                if method == "GET", path.hasPrefix("/v1/host-links/") {
                    if let link { return (200, link) }
                    return (404, ["error": ["code": "not_found", "message": "No machine is waiting with this code."]])
                }
                return (200, [String: Any]())
            }
        }
    }

    static func keys() -> AccountDeviceKeys { AccountDeviceKeys(noise: .init(), signing: .init()) }

    /// A record as the service sends it; its two code fields are always wrong here.
    static func device(_ k: AccountDeviceKeys, noise: Data? = nil, id: String? = nil) -> [String: Any] {
        ["id": id ?? k.deviceID, "name": "iPad", "platform": "ipados", "status": "pending", "is_current": false,
         "noise_pub": AccountB64.encode(noise ?? k.noisePub), "sign_pub": AccountB64.encode(k.signPub),
         "approval_code": "0000-0000", "approval_code_v2": "0000-0000-0000-0", "created_at": "2026-12-14T10:00:00Z"]
    }

    static func machine(_ k: AccountDeviceKeys, noise: Data? = nil) -> [String: Any] {
        ["id": AccountCerts.hostID(signPub: k.signPub), "name": "box", "os": "linux", "arch": "arm64", "version": "1", "online": false,
         "noise_pub": AccountB64.encode(noise ?? k.noisePub), "sign_pub": AccountB64.encode(k.signPub),
         "code": "0000-0000", "code_v2": "0000-0000-0000-0", "created_at": "2026-12-14T10:00:00Z"]
    }

    /// The answer to a link code: no `online`, the machine is not on the account yet.
    static func linkAnswer(_ k: AccountDeviceKeys) -> [String: Any] {
        machine(k).filter { $0.key != "online" }
    }

    func signedIn() throws -> (AccountStore, Service) {
        URLProtocol.registerClass(ApprovalStub.self)
        let (secrets, me) = try AccountUnavailableTests.signedIn()
        let service = Service(me: me)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("account-approval-\(UUID().uuidString)", isDirectory: true)
        let store = AccountStore(serviceURL: URL(string: "http://\(service.host)")!, launch: AccountStore.readSecrets(secrets, account: "default"),
                                 secrets: secrets, snapshotFolder: folder, autoRetry: false)
        return (store, service)
    }

    func signature(_ post: (String, [String: Any])) throws -> Data {
        try #require((post.1["cert_sig"] as? String).flatMap(AccountB64.decode))
    }

    // MARK: Devices

    @Test func approvingSignsTheKeysBehindTheCodeOnScreen() async throws {
        let (store, service) = try signedIn()
        let ipad = Self.keys()
        service.devices = [Self.device(ipad)]
        await store.reload()
        let d = try #require(store.pendingDevices.first)
        #expect(d.approvalCode == ipad.approvalCode)
        #expect(d.approvalCode?.count == 16)
        await store.approve(d)
        #expect(service.posts.map(\.0) == ["POST /v1/devices/\(ipad.deviceID)/approve"])
        let cert = AccountCerts.deviceCert(id: ipad.deviceID, noise: ipad.noisePub, sign: ipad.signPub, issuer: service.me.deviceID)
        #expect(AccountCerts.verify(signPub: service.me.signPub, message: cert, signature: try signature(service.posts[0])))
    }

    @Test func keysThatChangeAfterReadingAskAgainWithTheNewCode() async throws {
        let (store, service) = try signedIn()
        let ipad = Self.keys(), other = Self.keys()
        service.devices = [Self.device(ipad)]
        await store.reload()
        let read = try #require(store.pendingDevices.first)
        service.devices = [Self.device(ipad, noise: other.noisePub)]
        await store.refreshDevices()
        await store.approve(read)
        #expect(service.posts.isEmpty)
        #expect(store.errorMessage == ApprovalCode.deviceChanged)
        let now = try #require(store.pendingDevices.first)
        #expect(now.approvalCode == AccountCerts.approvalCode(signPub: ipad.signPub, noisePub: other.noisePub))
        #expect(now.approvalCode != read.approvalCode)
        // The new code was read: these keys are signed.
        await store.approve(now)
        #expect(service.posts.count == 1)
        let cert = AccountCerts.deviceCert(id: ipad.deviceID, noise: other.noisePub, sign: ipad.signPub, issuer: service.me.deviceID)
        #expect(AccountCerts.verify(signPub: service.me.signPub, message: cert, signature: try signature(service.posts[0])))
    }

    @Test func theQuestionStaysOnScreenWhenTheListReloads() async throws {
        let (store, service) = try signedIn()
        let ipad = Self.keys()
        service.devices = [Self.device(ipad)]
        await store.reload()
        let read = try #require(store.pendingDevices.first)
        service.devices = [Self.device(ipad, noise: Self.keys().noisePub)]
        await store.refreshDevices()
        await store.approve(read)
        await store.reload()
        #expect(store.errorMessage == ApprovalCode.deviceChanged)
        // Answered: the question goes away.
        await store.approve(try #require(store.pendingDevices.first))
        #expect(service.posts.count == 1)
        #expect(store.errorMessage == nil)
        // So does it when nothing waits any more.
        store.errorMessage = ApprovalCode.deviceChanged
        service.devices = []
        await store.reload()
        #expect(store.errorMessage == nil)
    }

    @Test func keysThatChangeDuringTheApprovalShowTheNewCodeAndAskAgain() async throws {
        let (store, service) = try signedIn()
        let ipad = Self.keys(), other = Self.keys()
        service.devices = [Self.device(ipad)]
        await store.reload()
        let read = try #require(store.pendingDevices.first)
        service.refuses = [Self.device(ipad, noise: other.noisePub)]
        await store.approve(read)
        #expect(store.errorMessage == ApprovalCode.deviceChanged)
        let now = try #require(store.pendingDevices.first)
        #expect(now.approvalCode == AccountCerts.approvalCode(signPub: ipad.signPub, noisePub: other.noisePub))
        await store.approve(now)
        #expect(service.posts.count == 2)
        let cert = AccountCerts.deviceCert(id: ipad.deviceID, noise: other.noisePub, sign: ipad.signPub, issuer: service.me.deviceID)
        #expect(AccountCerts.verify(signPub: service.me.signPub, message: cert, signature: try signature(service.posts[1])))
    }

    @Test func aRefusedApprovalOfTheSameKeysSaysWhy() async throws {
        let (store, service) = try signedIn()
        let ipad = Self.keys()
        service.devices = [Self.device(ipad)]
        await store.reload()
        service.refuses = service.devices
        await store.approve(try #require(store.pendingDevices.first))
        #expect(store.errorMessage == Service.refusal)
    }

    @Test func aRowRedrawnUnderTheFingerAsksAgain() async throws {
        let (store, service) = try signedIn()
        let ipad = Self.keys()
        service.devices = [Self.device(ipad)]
        await store.reload()
        service.devices = [Self.device(ipad, noise: Self.keys().noisePub)]
        await store.refreshDevices()
        // The button of the redrawn row already carries the new record.
        let now = try #require(store.pendingDevices.first)
        await store.approve(now)
        #expect(service.posts.isEmpty)
        #expect(store.errorMessage == ApprovalCode.deviceChanged)
        await store.approve(now)
        #expect(service.posts.count == 1)
    }

    @Test func aDeviceWithoutMatchingKeysHasNoCodeAndIsNotSigned() async throws {
        let (store, service) = try signedIn()
        let ipad = Self.keys()
        var none = Self.device(ipad)
        none["noise_pub"] = ""
        for (record, problem) in [(none, ApprovalCandidate.Problem.missingKeys),
                                  (Self.device(ipad, id: "dev_000000000000000000000000"), .otherKeys)] {
            service.devices = [record]
            await store.reload()
            let d = try #require(store.pendingDevices.first)
            #expect(d.approvalCode == nil)
            await store.approve(d)
            #expect(store.errorMessage == problem.text)
            let notice = AppNoticeSources.accountDeviceNotice(d)
            #expect(notice.body == problem.text)
            #expect(notice.actions == [.deny])
        }
        #expect(service.posts.isEmpty)
    }

    @Test func aWaitingDeviceShowsTheCodeOfItsOwnKeys() async throws {
        let (store, service) = try signedIn()
        await store.reload()
        #expect(store.profile != nil)
        #expect(store.approvalCode == AccountCerts.approvalCode(signPub: service.me.signPub, noisePub: service.me.noisePub))
    }

    // MARK: Notices

    @Test func aNoticeAnswersForTheCodeItShows() async throws {
        let (store, service) = try signedIn()
        let center = NoticeCenter(defaults: UserDefaults(suiteName: "approval.\(UUID().uuidString)")!)
        let ipad = Self.keys()
        service.devices = [Self.device(ipad)]
        await store.reload()
        let first = try #require(store.pendingDevices.first)
        var posted = AppNoticeSources.syncAccountDevices(store.pendingDevices, posted: [], center: center, account: store)
        #expect(posted == [first.approvalNoticeID])
        #expect(center.pendingNotices.first?.body == "Approve only if it shows code \(ipad.approvalCode).")

        // Other keys arrive: the old notice cannot approve them.
        service.devices = [Self.device(ipad, noise: Self.keys().noisePub)]
        await store.refreshDevices()
        let second = try #require(store.pendingDevices.first)
        await center.perform(AppNoticeAction.approve.id, on: first.approvalNoticeID)
        #expect(service.posts.isEmpty)
        #expect(center.answerErrors[first.approvalNoticeID] == ApprovalCode.deviceChanged)

        // A new notice shows the new code, and an answer to the old one does nothing.
        posted = AppNoticeSources.syncAccountDevices(store.pendingDevices, posted: posted, center: center, account: store)
        #expect(posted == [second.approvalNoticeID])
        #expect(center.pendingNotices.map(\.id) == [second.approvalNoticeID])
        #expect(center.pendingNotices.first?.body == "Approve only if it shows code \(second.approvalCode!).")
        await center.perform(AppNoticeAction.approve.id, on: first.approvalNoticeID)
        #expect(service.posts.isEmpty)
        await center.perform(AppNoticeAction.approve.id, on: second.approvalNoticeID)
        #expect(service.posts.count == 1)
    }

    /// The code of a card is on its own line, whole: the sentence does not hold it. The system
    /// notification has one text, so its body does.
    @Test func aCardHasItsCodeApartFromTheSentence() throws {
        let ipad = Self.keys()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(AccountDeviceRecord.self, from: JSONSerialization.data(withJSONObject: Self.device(ipad)))
        let r = AppNoticeSources.PairRequest(id: "r1", device: "iPhone", verificationCode: "120554", approvalCode: nil, remainingMs: 60000)
        for (n, code) in [(AppNoticeSources.accountDeviceNotice(record), ipad.approvalCode),
                          (AppNoticeSources.pairNotice(r, machine: "Studio"), "120554")] {
            #expect(n.code == code)
            #expect(n.sentence == "Approve only if it shows this code.")
            #expect(n.body == "Approve only if it shows code \(code).")
        }
        // No code to compare: the sentence is the body.
        let old = AppNoticeSources.PairRequest(id: "r2", device: "iPhone", verificationCode: "QYBE-BVNM", approvalCode: nil, remainingMs: 60000)
        let update = AppNoticeSources.pairNotice(old, machine: "Studio")
        #expect(update.code == nil)
        #expect(update.sentence == update.body)
    }

    #if os(macOS)
    /// One line at the usual sizes on an iPhone's width.
    @Test func theCodeOfACardIsOnOneLine() {
        func height(_ code: String?) -> CGFloat {
            let n = AppNotice(id: "n", kind: .deviceApproval, title: "iPad wants to join your Fondation account",
                              body: AppNotice.compareBody("783A-MRRV-TGP8-1"), code: code)
            let card = AppNoticeCard(notice: n, center: NoticeCenter(defaults: UserDefaults(suiteName: "card.\(UUID().uuidString)")!), banner: true)
            return NSHostingView(rootView: card.frame(width: 361).environment(\.noticeStaticRender, true)).fittingSize.height
        }
        #expect(height("783A-MRRV-TGP8-1") == height("1"))
    }
    #endif

    @Test func aMachinesRequestShowsThirteenCharactersOrAsksForAnUpdate() throws {
        func notice(_ fields: String) throws -> AppNotice {
            let r = try JSONDecoder().decode(AppNoticeSources.PairRequest.self, from: Data(#"{"id":"r1","device":"iPhone","remaining_ms":60000,\#(fields)}"#.utf8))
            return AppNoticeSources.pairNotice(r, machine: "Studio")
        }
        let both = try notice(#""verification_code":"QYBE-BVNM","verification_code_v2":"783A-MRRV-TGP8-1""#)
        #expect(both.body == "Approve only if it shows code 783A-MRRV-TGP8-1.")
        #expect(both.actions == AppNoticeKind.pairingRequest.standardActions)
        for fields in [#""verification_code":"QYBE-BVNM""#, #""verification_code":"QYBE-BVNM","verification_code_v2":"QYBE-BVNM""#] {
            let old = try notice(fields)
            #expect(old.body == "Update Fondation on Studio, then try approving again.")
            #expect(old.actions == [.deny])
        }
        // Pairing on the local network keeps its 6 digits.
        #expect(try notice(#""verification_code":"120554""#).body == "Approve only if it shows code 120554.")
    }

    // MARK: Machines

    @Test func aWaitingMachineIsSignedOnlyWithTheKeysThatWereRead() async throws {
        let (store, service) = try signedIn()
        let box = Self.keys(), other = Self.keys()
        service.machines = [Self.machine(box)]
        await store.reload()
        let read = try #require(store.hostRequests.first)
        #expect(read.approvalCode == box.approvalCode)
        service.machines = [Self.machine(box, noise: other.noisePub)]
        await store.reload()
        await store.approveHostRequest(read)
        #expect(service.posts.isEmpty)
        #expect(store.errorMessage == ApprovalCode.machineChanged)
        let now = try #require(store.hostRequests.first)
        #expect(now.approvalCode != read.approvalCode)
        await store.approveHostRequest(now)
        #expect(service.posts.map(\.0) == ["POST /v1/host-requests/\(read.id)/approve"])
        let cert = AccountCerts.hostCert(id: read.id, noise: other.noisePub, sign: box.signPub, issuer: service.me.deviceID)
        #expect(AccountCerts.verify(signPub: service.me.signPub, message: cert, signature: try signature(service.posts[0])))
    }

    @Test func anEightCharacterLinkCodeAsksForAnUpdateWithoutALookup() async throws {
        let (store, service) = try signedIn()
        service.link = Self.linkAnswer(Self.keys())
        #expect(await store.lookupLinkCode("qybe-bvnm") == nil)
        #expect(store.errorMessage == "This machine runs an older version of Fondation. Update it, then run `fondationd connect link` again.")
        #expect(await store.lookupLinkCode("783A-MRRV-T") == nil)
        #expect(store.errorMessage == ApprovalCode.enterCode)
        #expect(service.paths.isEmpty)
    }

    /// Services answer a link code with or without `online`; the app reads both.
    @Test func aMachineWithoutOnlineIsReadAsOffline() throws {
        func read(_ answer: [String: Any]) throws -> AccountHostRecord {
            try AccountAPI.decoder.decode(AccountHostRecord.self, from: JSONSerialization.data(withJSONObject: answer))
        }
        let box = Self.keys()
        let without = try read(Self.linkAnswer(box)), with = try read(Self.machine(box))
        #expect(without.online == false)
        #expect(without == with)
        #expect(try read(Self.machine(box).merging(["online": true]) { $1 }).online)
    }

    @Test func aTypedLinkCodeFindsAndSignsItsMachine() async throws {
        let (store, service) = try signedIn()
        let box = Self.keys()
        service.link = Self.linkAnswer(box)
        let typed = box.approvalCode.lowercased().replacingOccurrences(of: "-", with: " ")
        let h = try #require(await store.lookupLinkCode(typed))
        #expect(service.paths == ["GET /v1/host-links/\(box.approvalCode)"])
        #expect(await store.approveLinkCode(h, typed: typed))
        #expect(service.posts.map(\.0) == ["POST /v1/host-links/\(box.approvalCode)/approve"])
        let cert = AccountCerts.hostCert(id: h.id, noise: box.noisePub, sign: box.signPub, issuer: service.me.deviceID)
        #expect(AccountCerts.verify(signPub: service.me.signPub, message: cert, signature: try signature(service.posts[0])))
    }

    @Test func aRefusedLinkSaysWhy() async throws {
        let (store, service) = try signedIn()
        let box = Self.keys()
        service.link = Self.linkAnswer(box)
        let h = try #require(await store.lookupLinkCode(box.approvalCode))
        service.refuses = []
        #expect(await store.approveLinkCode(h, typed: box.approvalCode) == false)
        #expect(store.errorMessage == Service.refusal)
    }

    @Test func aMachineThatDoesNotGiveTheTypedCodeIsNeverLinked() async throws {
        let (store, service) = try signedIn()
        let box = Self.keys(), other = Self.keys()
        service.link = Self.linkAnswer(other)
        #expect(await store.lookupLinkCode(box.approvalCode) == nil)
        #expect(store.errorMessage == ApprovalCode.wrongMachine)
        let found = try AccountAPI.decoder.decode(AccountHostRecord.self, from: JSONSerialization.data(withJSONObject: Self.machine(other)))
        #expect(await store.approveLinkCode(found, typed: box.approvalCode) == false)
        #expect(store.errorMessage == ApprovalCode.wrongMachine)
        #expect(service.posts.isEmpty)
    }
}

/// Routes `http://approval-....test` to its `Service`; every other request goes on as usual.
final class ApprovalStub: URLProtocol, @unchecked Sendable {
    struct Services: @unchecked Sendable {
        private let lock = NSLock()
        private final class Box { var map: [String: AccountApprovalTests.Service] = [:] }
        private let box = Box()
        func withLock<T>(_ work: (inout [String: AccountApprovalTests.Service]) -> T) -> T { lock.withLock { work(&box.map) } }
    }
    static let services = Services()

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasPrefix("approval-") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let service = Self.services.withLock({ $0[url.host ?? ""] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (status, object) = service.answer(request.httpMethod ?? "GET", url.path, StubProtocol.body(of: request))
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
