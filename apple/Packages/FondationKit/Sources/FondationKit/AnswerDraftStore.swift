import Foundation
import Observation

/// Half-written answers to the questions of an agent, on this device (#16): they survive leaving the chat, the
/// background and a kill, as the drafts of messages do. One entry per request, gone with its answer.
@MainActor @Observable
public final class AnswerDraftStore {
    public static let shared = AnswerDraftStore()

    struct Entry: Codable, Equatable {
        var answers: [String: PendingUserInputDraft]
        var atMs: Int64
    }

    private var entries: [String: Entry]
    @ObservationIgnored private let disk: DeviceStore
    private static let storageKey = "fondation.answerDrafts"
    /// A question closed elsewhere never says so here: only the last ones stay.
    static let limit = 40

    public init(disk: DeviceStore = DeviceStore()) {
        self.disk = disk
        entries = disk.read(Self.storageKey) ?? [:]
    }

    public func answers(_ requestId: String?) -> [String: PendingUserInputDraft] { requestId.flatMap { entries[$0]?.answers } ?? [:] }

    /// The card of `requestId` now holds these answers. None: nothing is kept.
    public func keep(_ requestId: String?, _ answers: [String: PendingUserInputDraft]) {
        guard let requestId, self.answers(requestId) != answers else { return }
        let written = answers.filter { !$0.value.selectedOptionValues.isEmpty || !($0.value.customAnswer ?? "").isEmpty }
        entries[requestId] = written.isEmpty ? nil : Entry(answers: written, atMs: Int64(Date().timeIntervalSince1970 * 1000))
        while entries.count > Self.limit, let oldest = entries.min(by: { $0.value.atMs < $1.value.atMs })?.key { entries[oldest] = nil }
        disk.write(Self.storageKey, entries)
    }

    /// The question has its answer.
    public func drop(_ requestId: String?) { keep(requestId, [:]) }
}
