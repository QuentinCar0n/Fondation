@testable import FondationKit
@testable import FondationSpeech
import Foundation
import Testing

/// Send gives the words of a dictation to a message, and its audio with them (#18). The app is killed at each instant of that
/// step: the next launch offers the dictation again only if its words are nowhere else, and the message runs once.
@MainActor
struct DictationHandOverTests {
    /// What the disk holds when the app dies. `sent`: the host has the message.
    private struct Death { let at: String, folder: URL, sent: Bool }

    private final class Host: OutboxHost {
        let isConnected = true, outboxEnvironment: String? = nil
        var refuses = false
        private(set) var ran: [String: Int] = [:]
        func outboxRoute(_ m: OutboxMessage) -> MessageRoute { .turn }
        func outboxCreate(_ m: OutboxMessage) async -> OutboxReply { OutboxReply(status: 200) }
        func outboxSend(_ m: OutboxMessage) async -> OutboxReply {
            guard !refuses else { return OutboxReply(status: 400, failure: "No") }
            ran[m.idempotencyKey!] = 1
            return OutboxReply(status: 200)
        }
    }

    /// The three stores of the app on one folder.
    @MainActor private final class App {
        let takes: DictationDraftTakes, drafts: ComposerDraftStore, outbox: MessageOutbox
        /// The list of `DictationDraftTakes`.
        static func list(_ folder: URL) -> URL { folder.appendingPathComponent("Dictations/held.json") }

        init(_ folder: URL) {
            let defaults = UserDefaults(suiteName: "hand-over-\(UUID().uuidString)")!
            let disk = DeviceStore(folder: folder.appendingPathComponent("Unsent"), earlier: nil)
            takes = DictationDraftTakes(journal: DictationJournal(root: folder.appendingPathComponent("Dictations")), defaults: defaults)
            drafts = ComposerDraftStore(disk: disk, outboxKey: "outbox")
            outbox = MessageOutbox(storeKey: "outbox", disk: disk, takes: takes, drafts: drafts)
        }

        /// The rule of both apps at launch.
        func launch() {
            takes.reconcile { key in
                key.hasPrefix(DictationDraftTakes.message(""))
                    ? !outbox.rejected.isEmpty || outbox.messages.contains { $0.takesKey == key } : drafts.hasDraft(key)
            }
        }
    }

    /// Copies the disk before each change of a store: the app could die at any of them.
    @MainActor private final class Reaper {
        private(set) var deaths: [Death] = []
        private let folder: URL, host: Host
        init(_ folder: URL, _ host: Host) { self.folder = folder; self.host = host }

        func die(_ at: String) {
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("hand-over-\(UUID().uuidString)")
            try? FileManager.default.copyItem(at: folder, to: copy)
            deaths.append(Death(at: "\(deaths.count) \(at)", folder: copy, sent: !host.ran.isEmpty))
        }

        func watch(_ name: String, _ read: @escaping @MainActor @Sendable () -> Void) {
            withObservationTracking { read() } onChange: { MainActor.assumeIsolated { self.die(name); self.watch(name, read) } }
        }
    }

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hand-over-\(UUID().uuidString)")
    private let host = Host()

    /// Dictates in the chat A, sends, and gives a copy of the disk before each change of a store, and at the end.
    private func deaths() async throws -> (deaths: [Death], before: Data) {
        let app = App(folder)
        var take = DictationRecording(originKey: "A", originLabel: "Chat", language: .en)
        take.state = .transcribed; take.text = "spoken words"; take.transcribedAt = .now
        app.takes.journal.write(take)
        try Data(count: 64_000).write(to: app.takes.journal.folder(take.id).appendingPathComponent("part-0000.pcm"))
        app.drafts.save("A", .init(text: "spoken words"))
        app.drafts.flush()
        app.takes.hold(take.id, in: "A")
        let before = try Data(contentsOf: App.list(folder))
        let end = Reaper(folder, host)
        end.watch("message") { _ = app.outbox.messages }
        end.watch("draft") { _ = app.drafts.drafts }
        end.watch("list") { _ = app.takes.held }
        end.watch("refused") { _ = app.outbox.rejected }
        app.outbox.add(OutboxMessage(threadId: "A", text: "spoken words"), from: "A")
        await app.outbox.run("A", host: host)
        end.die("end")
        return (end.deaths, before)
    }

    /// `refuses`: the host does not want the message, whose words go back to the composer.
    @Test(arguments: [false, true]) func aKillAroundSendNeitherLosesNorRepeatsTheWords(refuses: Bool) async throws {
        host.refuses = refuses
        let (deaths, before) = try await deaths()
        #expect(deaths.count >= 6)
        for death in deaths {
            // With the list of the takes of that instant, and with the one of before Send: the disk may have refused it.
            for late in [false, true] {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hand-over-\(UUID().uuidString)")
                try FileManager.default.copyItem(at: death.folder, to: folder)
                if late { try before.write(to: App.list(folder)) }
                let app = App(folder), at: Comment = "\(death.at), late \(late)"
                app.launch()
                let kept = app.drafts.hasDraft("A") || !app.outbox.messages.isEmpty || !app.outbox.rejected.isEmpty
                #expect(kept || death.sent, "lost: \(at)")
                #expect(app.takes.toOffer().isEmpty, "offered again: \(at)")
                #expect(death.sent || app.takes.journal.pending().count == 1, "audio gone too early: \(at)")
                await app.outbox.flush(host: host)
                if !app.drafts.hasDraft("A"), !refuses {
                    #expect(app.takes.journal.pending().isEmpty && app.takes.held.values.allSatisfy(\.isEmpty), "audio left: \(at)")
                }
                #expect(app.takes.toOffer().isEmpty, "offered after the send: \(at)")
            }
        }
        #expect(host.ran.count == (refuses ? 0 : 1), "one message, one run")
    }
}
