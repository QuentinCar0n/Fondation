import Foundation

// The daemon and account events that feed the actionable notices (AppNotice.swift), shared by
// the Mac and iOS apps so both show the same requests with the same words:
//
// - a device that wants to join the Fondation account (account service, `v1/devices`);
// - a device that wants to connect to this machine (daemon `GET /api/pair/requests`, filed when
//   "Require approval for new devices" is on);
// - the connection to the machine, lost and back (inbox only, no banner: the apps already show
//   a reconnecting capsule).
//
// Remote desktop requests are posted by their own flow (kind `.remoteDesktopConsent`).

@MainActor
public enum AppNoticeSources {
    private static var accountTask: Task<Void, Never>?
    private static var pairTask: Task<Void, Never>?

    private static var delivery: SystemAppNoticeDelivery?
    private static var lostTask: Task<Void, Never>?

    /// What the apps call once at launch: system notifications with buttons, the account and
    /// pairing requests, and the connection to `store`'s machine. Idempotent.
    public static func start(store: FondationStoreViewModel, machineName: @escaping @MainActor () -> String) {
        if delivery == nil {
            let d = SystemAppNoticeDelivery()
            d.registerCategories()
            delivery = d
            NoticeCenter.shared.appDelivery = d
            trackConnection(store, machineName)
        }
        start(baseURL: { [weak store] in store?.baseURL ?? URL(string: "http://127.0.0.1:0")! }, machineName: machineName)
    }

    private static func trackConnection(_ store: FondationStoreViewModel, _ machineName: @escaping @MainActor () -> String) {
        withObservationTracking {
            _ = store.isConnected
        } onChange: { [weak store] in
            Task { @MainActor in
                guard let store else { return }
                connectionTick(store, machineName)
                trackConnection(store, machineName)
            }
        }
    }

    private static func connectionTick(_ store: FondationStoreViewModel, _ machineName: @escaping @MainActor () -> String) {
        lostTask?.cancel()
        if store.isConnected {
            connectionChanged(machine: machineName(), connected: true) {}
            return
        }
        // A short drop (sleep, network change) is not worth a notice.
        lostTask = Task { [weak store] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let store, !store.isConnected else { return }
            connectionChanged(machine: machineName(), connected: false) { [weak store] in store?.kickSync(reason: "notice retry") }
        }
    }

    /// Starts every shared source. Idempotent.
    /// - Parameters:
    ///   - baseURL: the daemon this app talks to (read again on every poll).
    ///   - machineName: shown in "wants to connect to <machine>".
    public static func start(baseURL: @escaping @MainActor () -> URL, machineName: @escaping @MainActor () -> String) {
        if accountTask == nil { accountTask = Task { await runAccountDevices() } }
        if pairTask == nil { pairTask = Task { await runPairRequests(baseURL: baseURL, machineName: machineName) } }
    }

    // MARK: Account devices

    /// Polls the account's device list every 15 s while this device is signed in and approved.
    static func runAccountDevices() async {
        var posted: Set<String> = []
        while !Task.isCancelled {
            if AccountStore.isSharedLoaded {
                let account = AccountStore.shared
                if account.isSignedIn, account.isApproved {
                    await account.refreshDevices()
                    let pending = account.devices.filter { $0.status == "pending" && !$0.isCurrent }
                    posted = syncAccountDevices(pending, posted: posted, center: .shared, account: account)
                }
            }
            try? await Task.sleep(for: .seconds(15))
        }
    }

    /// One notice per pending device and code. A device whose keys changed gets a new notice with
    /// its new code, and the one with the old code goes away. Returns the notices now posted.
    static func syncAccountDevices(_ pending: [AccountDeviceRecord], posted: Set<String>,
                                   center: NoticeCenter, account: AccountStore) -> Set<String> {
        let live = Set(pending.map(\.approvalNoticeID))
        for id in posted.subtracting(live) { center.withdraw(notice: id) }
        for d in pending { postAccountDevice(d, center: center, account: account) }
        return live
    }

    /// Without a code to compare there is no Allow button.
    public static func accountDeviceNotice(_ d: AccountDeviceRecord) -> AppNotice {
        AppNotice(id: d.approvalNoticeID, kind: .deviceApproval,
                  title: "\(d.name) wants to join your Fondation account",
                  body: d.approvalCode.map(AppNotice.compareBody) ?? d.approvalProblem ?? "",
                  source: d.name, actions: d.approvalCode == nil ? [.deny] : nil, createdAt: d.createdAt,
                  code: d.approvalCode)
    }

    /// Answers for `d` as the notice shows it: `approve` signs those keys or asks again.
    static func postAccountDevice(_ d: AccountDeviceRecord, center: NoticeCenter, account: AccountStore) {
        let id = d.approvalNoticeID
        center.post(accountDeviceNotice(d)) { [weak center] action in
            guard account.devices.contains(where: { $0.id == d.id }) else { return false }
            switch action {
            case AppNoticeAction.approve.id: await account.approve(d)
            case AppNoticeAction.deny.id: await account.deny(d)
            default: return false
            }
            if account.devices.first(where: { $0.id == d.id })?.status != "pending" { return true }
            center?.answerErrors[id] = account.errorMessage
            return false
        }
    }

    // MARK: Pair requests

    struct PairRequest: Decodable {
        let id: String
        let device: String
        let verificationCode: String
        /// The 13-character code of a Fondation Connect device, from an up to date machine.
        let approvalCode: String?
        let remainingMs: Int64
        enum CodingKeys: String, CodingKey {
            case id, device
            case verificationCode = "verification_code"
            case approvalCode = "verification_code_v2"
            case remainingMs = "remaining_ms"
        }

        /// The code to compare: 13 characters for a Fondation Connect device, 6 digits for a
        /// browser or app pairing on the local network. nil: this machine sent neither.
        var codeToCompare: String? {
            if approvalCode != nil { return ApprovalCode.printed(approvalCode) }
            let digits = verificationCode.filter(\.isNumber)
            return digits.count == 6 && verificationCode.count <= 7 ? verificationCode : nil
        }
    }

    struct PairList: Decodable { let requests: [PairRequest] }

    static func runPairRequests(baseURL: @escaping @MainActor () -> URL, machineName: @escaping @MainActor () -> String) async {
        var watch: LongPoll?
        var posted: Set<String> = []
        while !Task.isCancelled {
            let url = baseURL().appendingPathComponent("api/pair/requests")
            if watch?.url != url { watch = LongPoll(url, fallback: .seconds(3)) }
            guard let data = await watch?.next() else { return }
            guard let list = try? JSONDecoder().decode(PairList.self, from: data) else { continue }
            let live = Set(list.requests.map(\.id))
            // Decided on another device or expired.
            for id in posted.subtracting(live) { NoticeCenter.shared.withdraw(notice: AppNoticeID.pairRequest(id)) }
            posted = live
            let base = baseURL()
            for r in list.requests {
                let notice = pairNotice(r, machine: machineName())
                NoticeCenter.shared.post(notice) { action in
                    guard action == AppNoticeAction.approve.id || action == AppNoticeAction.deny.id else { return false }
                    return await decidePair(base, r.id, approve: action == AppNoticeAction.approve.id)
                }
            }
        }
    }

    static func pairNotice(_ r: PairRequest, machine: String, now: Date = Date()) -> AppNotice {
        AppNotice(id: AppNoticeID.pairRequest(r.id), kind: .pairingRequest,
                  title: "\(r.device) wants to connect to \(machine)",
                  body: r.codeToCompare.map(AppNotice.compareBody)
                      ?? "Update Fondation on \(machine), then try approving again.",
                  source: r.device, actions: r.codeToCompare == nil ? [.deny] : nil, createdAt: now,
                  expiresAt: now.addingTimeInterval(max(1, Double(r.remainingMs) / 1000)), code: r.codeToCompare)
    }

    /// The daemon requires its API token on these routes: the local daemon's token goes with the
    /// request (`LocalDaemonAuth`, one retry after a 401), like every other daemon call.
    static func decidePair(_ base: URL, _ id: String, approve: Bool) async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("api/pair/requests/\(id)/\(approve ? "approve" : "deny")"))
        req.httpMethod = "POST"
        let resp = try? await DaemonClient.shared.data(for: req)
        return (resp?.1 as? HTTPURLResponse)?.statusCode == 200
    }

    // MARK: Samples

    /// Sample requests for captures and previews (debug hooks of the apps). Answers only close them.
    public static func postSamples() {
        let c = NoticeCenter.shared
        c.post(AppNotice(id: AppNoticeID.pairRequest("sample"), kind: .pairingRequest,
                         title: "Pixel 9 wants to connect to Studio", body: AppNotice.compareBody("120-554"), code: "120-554"))
        c.resolve(notice: AppNoticeID.pairRequest("sample"), outcome: AppNoticeAction.deny.id)
        c.post(AppNotice(id: AppNoticeID.accountDevice("sample", code: ""), kind: .deviceApproval,
                         title: "iPad wants to join your Fondation account",
                         body: AppNotice.compareBody("783A-MRRV-TGP8-1"), source: "iPad", code: "783A-MRRV-TGP8-1")) { _ in true }
        c.post(AppNotice(id: AppNoticeID.remoteDesktop("sample"), kind: .remoteDesktopConsent,
                         title: "Alex's iPhone wants to control this Mac",
                         body: "Through Fondation Connect. Screen, pointer and keyboard.")) { _ in true }
    }

    // MARK: Connection

    /// Call when the connection state changes. Lost: an inbox entry with Retry; back: it moves
    /// to Recent as "Back online".
    public static func connectionChanged(machine: String, connected: Bool, retry: @escaping @MainActor () -> Void) {
        let id = AppNoticeID.connection("current")
        if connected {
            NoticeCenter.shared.withdraw(notice: id)
            return
        }
        NoticeCenter.shared.post(AppNotice(id: id, kind: .connection, title: "\(machine) is unreachable",
                                           body: "Fondation reconnects on its own.", source: machine,
                                           alert: false)) { action in
            if action == AppNoticeAction.retry.id { retry() }
            // Retry does not close the notice: it closes when the connection is back.
            return false
        }
    }
}
