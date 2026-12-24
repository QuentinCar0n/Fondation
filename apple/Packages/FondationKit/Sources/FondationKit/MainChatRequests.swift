import FondationWidgetCore
import SwiftUI

// The decisions that wait in the other chats (#28), answered above the composer of the main chat. The
// card stays there until it is answered: whatever the person reads, whatever news comes after it.
// The answer goes to the chat that asks. Nothing here answers for the person.

/// One request that waits.
struct MainChatAsk: Identifiable, Equatable {
    let threadId: String
    let title: String
    let projectName: String
    let item: TurnItem
    let sinceMs: Int64
    /// The id of the request, or of the plan.
    let id: String

    /// Oldest first. A request waits for its real item: the live view holds one short line of it, and
    /// nobody approves a command they cannot read whole.
    static func all(_ overview: MainChatOverview?, requests: [ChildRequestEntry], items: [String: TurnItem]) -> [MainChatAsk] {
        let real = Dictionary(requests.map { ($0.item.kind.requestId ?? $0.item.id, $0) }, uniquingKeysWith: { a, _ in a })
        var list: [MainChatAsk] = []
        for chat in overview?.chats ?? [] {
            for decision in chat.waitsFor {
                let id = decision.requestId
                guard let item = real[id]?.item ?? items[id] else { continue }
                list.append(.init(threadId: chat.threadId, title: chat.title, projectName: chat.projectName, item: item, sinceMs: chat.sinceMs, id: id))
            }
        }
        let known = Set((overview?.chats ?? []).flatMap(\.waitsFor).map(\.requestId))
        for (id, entry) in real where !known.contains(id) {
            list.append(.init(threadId: entry.threadId, title: entry.title, projectName: "", item: entry.item, sinceMs: entry.item.createdAtMs, id: id))
        }
        return list.sorted { ($0.sinceMs, $0.id) < ($1.sinceMs, $1.id) }
    }

    /// The one on screen stays when others come. Once it is answered, the oldest takes its place.
    static func index(_ asks: [MainChatAsk], shown: String?) -> Int? {
        asks.firstIndex { $0.id == shown } ?? (asks.isEmpty ? nil : 0)
    }
}

/// Above the composer of the main chat: the request that waits, and how many chats need the person,
/// run or failed.
struct MainChatComposerStack: View {
    let store: FondationStoreViewModel
    @State private var shown: String?
    private var center: MainChatCenter { .shared }

    var body: some View {
        let asks = center.asks
        VStack(spacing: 8) {
            if let i = MainChatAsk.index(asks, shown: shown) {
                MainChatRequestPanel(store: store, ask: asks[i], place: i + 1, count: asks.count) {
                    shown = asks[(i + 1) % asks.count].id
                }
                .onChange(of: asks[i].id, initial: true) { _, id in shown = id }
            }
            if let counts = center.overview?.counts, let summary = MainChatWords.summary(counts) {
                MainChatStatusStrip(text: summary, needsYou: (counts["waiting"] ?? 0) > 0)
            }
        }
        #if os(iOS)
        .padding(.bottom, 8)
        #endif
    }
}

/// The chat that asks, then its card, as tall as the screen allows: past that the card scrolls, from
/// its question.
private struct MainChatRequestPanel: View {
    let store: FondationStoreViewModel
    let ask: MainChatAsk
    let place: Int
    let count: Int
    let onNext: () -> Void
    @State private var folded: String?
    @State private var ready: String?
    @State private var contentHeight: CGFloat = 1
    #if os(iOS)
    private static let target: CGFloat = 44
    private static let tallest: CGFloat = .infinity
    #else
    private static let target: CGFloat = 32
    private static let tallest: CGFloat = 480
    #endif

    var body: some View {
        let open = folded != ask.id
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                MainChatLine(status: .needsYou, title: ask.title,
                             spoken: [ask.title, ask.projectName, "Needs you"].filter { !$0.isEmpty }.joined(separator: ", ")) {
                    MainChatCenter.shared.openChat(ask.threadId)
                }
                .accessibilityIdentifier("fd.mainChat.request")
                if count > 1 {
                    Button(action: onNext) {
                        HStack(spacing: 4) {
                            Text("\(place) of \(count)").textFont(13, weight: .medium).monospacedDigit().lineLimit(1)
                            Image(systemName: "chevron.right").textFont(10, weight: .semibold)
                        }
                        .foregroundStyle(.secondary)
                        .frame(minWidth: Self.target, minHeight: Self.target)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Request \(place) of \(count)")
                    .accessibilityHint("Shows the next one")
                    .accessibilityIdentifier("fd.mainChat.request.next")
                }
                Button { folded = open ? ask.id : nil } label: {
                    Image(systemName: open ? "chevron.down" : "chevron.up").textFont(12, weight: .semibold)
                        .foregroundStyle(.secondary)
                        .frame(width: Self.target, height: Self.target)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(open ? "Hide the request" : "Show the request")
                .accessibilityIdentifier("fd.mainChat.request.fold")
            }
            if open {
                ScrollView {
                    MainChatRequestCard(item: ask.item, store: store)
                        .padding(.bottom, 12)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .id(ask.id)
                .scrollBounceBehavior(.basedOnSize)
                .frame(minHeight: min(contentHeight, 44), maxHeight: min(max(1, contentHeight), Self.tallest))
                // A card that comes under the finger does not take the tap meant for the last one.
                .allowsHitTesting(ready == ask.id)
            }
        }
        .padding(.horizontal, 12)
        .modifier(ChildRequestsSurface())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.mainChat.request.panel")
        #if os(iOS)
        .holdsPullDown { folded = ask.id } // as its button does; it never closes the chat
        #endif
        .environment(\.timelineStore, store)
        // The pill of the chat stays for a request that is folded, or behind this one.
        .onChange(of: open ? ask.id : nil, initial: true) { _, seen in tellPill(seen) }
        .onChange(of: MainChatCenter.shared.asks.map(\.id)) { _, _ in tellPill(open ? ask.id : nil) }
        .onDisappear { ChildRequestsInline.shared.set(MainChat.threadId, []) }
        .task(id: ask.id) {
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { ready = ask.id }
        }
    }

    private func tellPill(_ seen: String?) {
        ChildRequestsInline.shared.set(MainChat.threadId, MainChatCenter.shared.asks.map { ($0.id, $0.threadId) }, seen: Set([seen].compactMap { $0 }))
    }
}
