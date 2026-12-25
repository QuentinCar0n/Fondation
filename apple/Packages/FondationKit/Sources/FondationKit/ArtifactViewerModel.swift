import SwiftUI

/// State of the artifact viewer (#31): the live card, its versions, and the change being written.
@MainActor @Observable
final class ArtifactViewerModel {
    let store: FondationStoreViewModel
    /// The card as it was last seen: it stays readable when its chat leaves the screen.
    @ObservationIgnored private var known: TurnItem
    private(set) var versions: [ArtifactDetailDTO.Version] = []
    /// The list of versions had no answer: the strip offers Retry.
    private(set) var versionsMissing = false
    /// Pages read from the daemon, by version.
    private(set) var pages: [Int: String] = [:]
    /// The version strip is open.
    var browsing = false { didSet { if !browsing { selected = nil; comparing = false } } }
    /// An older version on screen, nil for the current one.
    var selected: Int?
    var comparing = false
    /// Compare was open: the page that comes back from it is a new one.
    @ObservationIgnored private(set) var compared = false
    /// The page on screen, and its picture from the moment Compare opened.
    @ObservationIgnored weak var page: ArtifactPageHost?
    @ObservationIgnored private var kept: (version: Int, look: ArtifactLook, picture: ArtifactStandIn)?
    /// A version that is no longer kept, or no answer.
    private(set) var missing: Set<Int> = []
    /// The picture of the card, on screen until the live page is drawn.
    var opening: CGImage?
    /// The same picture, kept for the share sheet with the version it shows.
    @ObservationIgnored private var cover: (version: Int, image: CGImage)?
    /// The picture that the card of the conversation asks for.
    @ObservationIgnored private let cardPicture: ArtifactPictureRequest?

    enum Sending: Equatable { case idle, sending, failed(String) }
    private(set) var sending = Sending.idle
    /// The person asked for a change here: the viewer says that the agent is on it.
    private(set) var asked = false
    @ObservationIgnored private var attempt: OutboxMessage?
    /// Changes asked without a connection wait there, like any message (#16).
    private let outbox: MessageOutbox
    @ObservationIgnored private var lastForm: ArtifactFormDraft?

    init(_ item: TurnItem, store: FondationStoreViewModel, opening: CGImage? = nil, cardPicture: ArtifactPictureRequest? = nil,
         outbox: MessageOutbox = .shared) {
        known = item
        self.outbox = outbox
        self.opening = opening
        self.cardPicture = cardPicture
        self.store = store
        draft = Self.drafts[item.id] ?? ""
        cover = opening.map { (card.version, $0) }
    }

    // MARK: The card

    var item: TurnItem {
        if let live = ArtifactLookup.current(known, in: store) { known = live }
        return known
    }

    var card: ArtifactCardDTO {
        item.kind.artifact ?? ArtifactCardDTO(id: known.id, kind: "page", state: "ready", version: 1, versionCount: 1)
    }
    var title: String { item.kind.title.flatMap { $0.isEmpty ? nil : $0 } ?? card.contentKind.title }

    /// The version on screen: the one picked in the strip, else the current one.
    var shown: Int { selected ?? card.version }
    var showsCurrent: Bool { shown == card.version }

    func html(_ version: Int) -> String? { version == card.version ? item.kind.html : pages[version] }

    /// A picture of the version on screen, when one was already made.
    func picture(_ look: ArtifactLook) -> CGImage? {
        if let html = html(shown), let thumb = ArtifactPictures.shared.ready(ArtifactPictureRequest.thumb(card.id, shown, html, look).key) { return thumb }
        return cover.flatMap { $0.version == shown ? $0.image : nil }
    }

    /// Opens or closes Compare. Its pages are new ones: the one on screen leaves its picture.
    func compare(_ look: ArtifactLook) async {
        guard !comparing else { comparing = false; return }
        let version = shown
        let picture = await page?.still()
        guard browsing, older != nil, !comparing else { return }
        kept = picture.map { (version, look, $0) }
        compared = true
        comparing = true
    }

    /// What stands in for a page that is not painted yet: the page that was on screen, the picture of the card,
    /// or the small picture of the strip where it is not enlarged much.
    func still(_ version: Int, _ look: ArtifactLook, width: CGFloat) -> ArtifactStandIn? {
        if let kept, kept.version == version, kept.look == look { return kept.picture }
        guard let html = html(version) else { return nil }
        if let cardPicture, cardPicture.look == look {
            let made = ArtifactPictures.shared.ready(cardPicture.of(version, html).key) ?? cover.flatMap { $0.version == version ? $0.image : nil }
            if let picture = made.map(cardStandIn), picture.standsIn(at: width) { return picture }
        }
        let small = ArtifactPictureRequest.thumb(card.id, version, html, look)
        guard width <= small.size.width * 1.25, let ready = ArtifactPictures.shared.ready(small.key) else { return nil }
        return ArtifactStandIn(image: ready, size: small.size)
    }

    /// The picture that the viewer opens with.
    var openingPicture: ArtifactStandIn? { opening.map(cardStandIn) }

    /// A picture of the card, with the size of the page it was drawn from.
    private func cardStandIn(_ image: CGImage) -> ArtifactStandIn {
        ArtifactStandIn(image: image, size: cardPicture?.size ?? CGSize(width: image.width, height: image.height))
    }

    /// What the shown version is compared with the current one: itself, or the one before.
    var older: Int? {
        if !showsCurrent { return shown }
        return versions.last { $0.version < card.version }?.version
    }

    /// Changes when the versions must be read again.
    var versionsKey: String { "\(card.id)#\(card.version)" }

    func loadVersions() async {
        guard card.versionCount > 1 else { return }
        versionsMissing = false
        if let detail = await store.artifactDetail(card.id) {
            versions = detail.versions
        } else if !Task.isCancelled {
            versionsMissing = true
        }
    }

    func loadPage(_ version: Int) async {
        guard version != card.version, pages[version] == nil else { return }
        missing.remove(version)
        if let page = await store.artifactVersion(card.id, version) {
            pages[version] = page.html
        } else if !Task.isCancelled {
            missing.insert(version)
        }
    }

    // MARK: Change

    /// Drafts outlive the viewer, until the app quits.
    private static var drafts: [String: String] = [:]
    var draft: String {
        didSet {
            Self.drafts[known.id] = draft.isEmpty ? nil : draft
            if case .failed = sending { sending = .idle }
        }
    }

    var canSend: Bool { sending != .sending && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The answers of a form in the page: words in the field, that only the person can send.
    func fill(_ form: ArtifactFormDraft) {
        draft = form.merged(into: draft, replacing: lastForm)
        lastForm = form
    }

    func send() async {
        guard canSend else { return }
        await ask(draft)
    }

    /// The agent stopped or gave up: ask again. A change the host could not take is sent again as it was.
    func retry() async {
        if let unsent { await outbox.retry(unsent.id, host: store) } else { await ask("Try again.") }
    }

    private func ask(_ words: String) async {
        let message = ArtifactReference(id: card.id, version: shown, title: title).message(words)
        var m = attempt.flatMap { $0.text == message ? $0 : nil } ?? OutboxMessage(threadId: item.threadId, text: message)
        sending = .sending
        if case .failed(let reason) = await store.askArtifactChange(&m, outbox: outbox) {
            attempt = m
            sending = .failed(reason)
            return
        }
        attempt = nil
        lastForm = nil
        sending = .idle
        if draft == words { draft = "" }
        asked = true
        if browsing { browsing = false }
    }

    // MARK: Status

    enum Status: Equatable {
        case none
        case working(String)
        /// On this device until the connection is back.
        case waiting(String)
        case problem(String, retry: Bool)
    }

    /// The change of this artifact that is still in the outbox.
    private var unsent: OutboxMessage? { outbox.artifactChange(card.id, in: known.threadId) }

    private var agentWorks: Bool {
        for page in [store.currentPage, store.sideChatPage].compactMap({ $0 }) where page.thread.id == known.threadId {
            return page.thread.runState.isWorking
        }
        return false
    }

    var status: Status {
        if case .failed(let reason) = sending { return .problem(reason, retry: false) }
        if let unsent {
            switch unsent.sendState {
            case .queued: return outbox.isSending(unsent.id) ? .working("Sending") : .waiting(MessageSendState.queued.footnote)
            case .sending: return .working("Sending")
            case .failed: return .problem(unsent.failure ?? "Not sent", retry: true)
            }
        }
        switch card.phase {
        case .creating: return .working("Creating")
        case .updating: return .working("Updating")
        case .failed: return agentWorks && asked ? .working("Working") : .problem(card.error ?? "Not updated", retry: true)
        case .ready: return asked && agentWorks ? .working("Working") : .none
        }
    }

    /// A new version arrived: the request is done, and an older version on screen stays there.
    func versionChanged() {
        asked = false
        if let selected, selected == card.version { self.selected = nil }
        // The card is not drawn while the viewer covers it: its new picture is ready when the viewer closes.
        guard let cardPicture, let html = html(card.version), !html.isEmpty else { return }
        let next = cardPicture.of(card.version, html)
        Task { _ = await ArtifactPictures.shared.picture(next) }
    }
}

/// Names of versions, the same in the strip, over a page and for VoiceOver.
enum ArtifactVersionText {
    static func name(_ version: Int, current: Int) -> String { version == current ? "Current" : "Version \(version)" }

    /// When it was made, and what changed when the agent said so.
    static func detail(_ v: ArtifactDetailDTO.Version, now: Date = Date(), calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: Double(v.createdAtMs) / 1000)
        let when: String
        if calendar.isDate(date, inSameDayAs: now) {
            when = date.formatted(date: .omitted, time: .shortened)
        } else if let days = calendar.dateComponents([.day], from: date, to: now).day, (0..<6).contains(days) {
            when = date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        } else {
            when = date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
        }
        guard let note = v.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty else { return when }
        return "\(when), \(note)"
    }
}
