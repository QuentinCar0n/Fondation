import Foundation
import Observation

/// Takes whose words sit in a draft or in a message on its way (#16, #18). The audio of a take stays in the
/// journal until those words are really sent, or thrown away on purpose. The list survives a kill, as the
/// drafts and the outbox do: a take the app already gave to a draft is not offered a second time.
///
/// A key is a draft (thread id, `draft:<project>`...) or a message (`message(_:)`, with its run id).
@MainActor
@Observable
public final class DictationDraftTakes {
    public static let shared = DictationDraftTakes(journal: DictationJournal(root: DictationJournal.appRoot()))

    public private(set) var held: [String: [UUID]]
    @ObservationIgnored public let journal: DictationJournal
    private static let storageKey = "fondation.dictation.takesInDrafts"
    /// Next to the audio, in a file: it is on the disk when the write returns, as the drafts and the outbox are. In
    /// UserDefaults, where the version before kept it, a write can be late or lost when the app is killed.
    private var file: URL { journal.root.appendingPathComponent("held.json") }

    public init(journal: DictationJournal, defaults: UserDefaults = .standard) {
        self.journal = journal
        held = [:]
        let saved = (try? Data(contentsOf: file)) ?? defaults.data(forKey: Self.storageKey)
        held = saved.flatMap { try? JSONDecoder().decode([String: [UUID]].self, from: $0) } ?? [:]
    }

    public nonisolated static func message(_ runId: String) -> String { "message:" + runId }

    public var ids: Set<UUID> { Set(held.values.joined()) }

    /// Takes whose words left their draft and are not with the host yet: words found since can't join them.
    public var onTheirWay: Set<UUID> { Set(held.filter { $0.key.hasPrefix("message:") || $0.key.hasPrefix(Self.aside) }.values.joined()) }
    private static let aside = "answer:"

    /// The words of `id` are now in the draft `key`.
    public func hold(_ id: UUID, in key: String) {
        guard held[key]?.contains(id) != true else { return }
        held[key, default: []].append(id)
        persist()
        journal.update(id) { $0.deliveredAt = .now }
    }

    /// The draft became a message, or a refused message came back to a draft.
    public func move(from key: String, to other: String) {
        guard key != other, let ids = held.removeValue(forKey: key) else { return }
        held[other, default: []] += ids.filter { held[other]?.contains($0) != true }
        persist()
    }

    /// At launch: a message on the disk says that it holds these takes. Whatever this list still says, they are there.
    public func belong(_ ids: [UUID], to key: String) {
        guard !ids.isEmpty, held[key] != ids else { return }
        for other in held.keys where other != key {
            held[other]?.removeAll(where: ids.contains)
            if held[other]?.isEmpty == true { held[other] = nil }
        }
        held[key] = ids
        persist()
    }

    /// An answer goes straight to the host, not through the outbox (approval, side question, question card,
    /// queued message). Called before the field is emptied: its takes wait under the key it returns, until
    /// `settle` says what became of the answer.
    public func setAside(_ key: String) -> String {
        let answer = Self.aside + UUID().uuidString
        move(from: key, to: answer)
        return answer
    }

    /// The host has the answer: its audio can go. Else the text is in the draft `key` again, with its takes.
    public func settle(_ answer: String, delivered: Bool, backTo key: String) {
        if delivered { confirm(answer) } else { move(from: answer, to: key) }
    }

    /// The message was delivered, or the draft was thrown away: the words are safe or no longer wanted. The
    /// audio goes, except the stretches no engine has transcribed yet (`DictationJournal.confirmSent`).
    public func confirm(_ key: String) {
        guard let ids = held[key] else { return }
        for id in ids { journal.confirmSent(id) } // first: killed before the list is written, nothing is left to offer
        held[key] = nil
        persist()
    }

    /// At launch: a draft that came back empty no longer holds its takes. They are offered again.
    public func reconcile(holdsText: (String) -> Bool) {
        let kept = held.filter { holdsText($0.key) }
        guard kept.count != held.count else { return }
        held = kept
        persist()
    }

    /// After a take ended with words: held by the draft that received them. A take that gave nothing stays
    /// among the saved ones.
    public func holdEnded(_ session: DictationSession, in key: String) {
        guard let id = session.recordingId, let r = journal.recording(id),
              r.state == .transcribed || r.lastError == "partial" else { return }
        hold(id, in: key)
    }

    private func persist() {
        try? FileManager.default.createDirectory(at: journal.root, withIntermediateDirectories: true)
        try? JSONEncoder().encode(held).write(to: file, options: .atomic)
    }
}

extension DictationJournal {
    /// The app's own folder. On the Mac, Application Support is shared by every app of the user: the journal
    /// goes under the bundle id.
    public static func appRoot(bundleId: String? = Bundle.main.bundleIdentifier) -> URL {
        #if os(macOS)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(bundleId ?? "com.ultra.fondation", isDirectory: true)
            .appendingPathComponent("Dictations", isDirectory: true)
        #else
        return defaultRoot()
        #endif
    }
}

extension DictationRecording {
    /// "0:42"
    public var clock: String {
        let s = Int(seconds.rounded())
        return "\(s / 60):\(String(format: "%02d", s % 60))"
    }
}
