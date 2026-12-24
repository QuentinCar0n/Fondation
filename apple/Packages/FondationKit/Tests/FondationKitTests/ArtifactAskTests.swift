import Foundation
import SwiftUI
import Testing
@testable import FondationKit

/// A change asked in the viewer of an artifact (#31) while the machine is away (#16), and the prompt of its field.
@MainActor
struct ArtifactAskTests {
    private let sent = "Make the bars weekly.\n\n[Artifact art_1, version 3, \"Focus this week\"]"

    private func box() -> MessageOutbox {
        MessageOutbox(storeKey: "t", disk: DeviceStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent("ask-\(UUID().uuidString)"),
                                                       earlier: UserDefaults(suiteName: "ask-\(UUID().uuidString)")!))
    }

    /// Port 9 answers nothing: the machine is away.
    private func viewer(_ outbox: MessageOutbox, connected: Bool = false) throws -> ArtifactViewerModel {
        let item = try JSONDecoder().decode(TurnItem.self, from: Data("""
        {"id":"i-\(UUID().uuidString)","thread_id":"A","run_id":"r","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"html_visual",\
        "title":"Focus this week","html":"<p>1</p>","artifact":{"id":"art_1","kind":"chart","state":"ready","version":3,"version_count":3}}}
        """.utf8))
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
        store.isConnected = connected
        return ArtifactViewerModel(item, store: store, outbox: outbox)
    }

    @Test func aChangeAskedOfflineWaitsLikeAnyMessage() async throws {
        let outbox = box(), model = try viewer(outbox)
        model.draft = "Make the bars weekly."
        await model.send()
        #expect(outbox.messages.map(\.text) == [sent])
        #expect(outbox.messages.first?.sendState == .queued)
        #expect(model.draft.isEmpty)
        #expect(model.status == .waiting("Will send when connected"))
        // Taken back in the chat: the viewer has nothing to wait for.
        outbox.take(try #require(outbox.messages.first).id)
        #expect(model.status == .none)
    }

    /// The answer was lost: the next try must be the same message, on the same way.
    @Test func aChangeWithoutAnAnswerWaitsWithItsRoute() async throws {
        let outbox = box(), model = try viewer(outbox, connected: true)
        model.draft = "Make the bars weekly."
        await model.send()
        #expect(outbox.messages.map(\.text) == [sent])
        #expect(outbox.messages.first?.route == .turn)
        #expect(outbox.messages.first?.runId != nil && outbox.messages.first?.idempotencyKey != nil)
        #expect(model.sending == .idle && model.draft.isEmpty)
    }

    #if os(macOS)
    /// At the largest text on a folded screen the prompt was cut: "Ask for a chan…".
    @Test func thePromptOfTheFieldWraps() {
        func height(_ width: CGFloat) -> CGFloat {
            NSHostingView(rootView: ArtifactAskInput(text: .constant("")).frame(width: width)).fittingSize.height
        }
        #expect(height(70) > height(400) * 1.6)
    }
    #endif
}
