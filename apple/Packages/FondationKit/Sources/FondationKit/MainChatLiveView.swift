import FondationWidgetCore
import SwiftUI

// The live view of the main chat (#28): every chat of every project by state, one line each, a tap
// opens it. It comes from the daemon's memory, and is read again on its events (MainChatCenter).

struct MainChatLiveList: View {
    let overview: MainChatOverview
    let onOpen: (String) -> Void

    var body: some View {
        let named = MainChatWords.sameTitle(overview.chats.map { ($0.threadId, $0.title) })
        ForEach(overview.sections) { section in
            Section {
                ForEach(section.chats) { chat in
                    MainChatLine(status: nil, title: chat.title, project: named.contains(chat.title) ? chat.projectName : nil,
                                 detail: chat.words, trailing: FStyle.relative(chat.sinceMs), spoken: chat.spoken) { onOpen(chat.threadId) }
                        .accessibilityIdentifier("fd.mainChat.live.chat")
                }
            } header: {
                MainChatLiveHeader(state: section.state, count: section.count)
            }
        }
        if overview.more > 0 {
            Text("\(overview.more) more").textFont(13).foregroundStyle(.secondary)
        }
    }
}

private struct MainChatLiveHeader: View {
    let state: MainChatOverview.State
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Text(MainChatWords.title(state))
                .foregroundStyle(state == .waiting ? AnyShapeStyle(FStatus.needsYouColor) : AnyShapeStyle(.secondary))
            Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
        }
        .textFont(13, weight: .semibold)
        .textCase(nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .e2eMarker("fd.mainChat.live.section", value: "\(state.rawValue) \(count)")
    }
}

extension MainChatOverview.Chat {
    /// What the line says after the name of the chat.
    var words: String? {
        switch phase {
        case .waiting: waitsFor.first.flatMap(MainChatWords.ask)
        case .blocked: resetAtMs.map(MainChatWords.resets) ?? detail
        case .failed: detail
        case .running, .queued, .finished: nil
        }
    }

    var spoken: String {
        [title, projectName, MainChatWords.title(phase), words ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// The page or popover that holds the list.
struct MainChatLivePage: View {
    let onOpen: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    private var center: MainChatCenter { .shared }

    var body: some View {
        #if os(iOS)
        NavigationStack {
            Group {
                if let overview = center.overview, !overview.chats.isEmpty {
                    FGroupedList { MainChatLiveList(overview: overview, onOpen: onOpen) }
                } else {
                    nothing.background(FStyle.canvas(scheme).ignoresSafeArea())
                }
            }
            .navigationTitle("Chats now")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if #available(iOS 26.0, *) {
                        Button(role: .close) { dismiss() }.accessibilityIdentifier("fd.mainChat.live.close")
                    } else {
                        Button { dismiss() } label: { Image(systemName: "xmark") }
                            .accessibilityLabel("Close")
                            .accessibilityIdentifier("fd.mainChat.live.close")
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(FStyle.canvas(scheme))
        #else
        Group {
            if let overview = center.overview, !overview.chats.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) { MainChatLiveList(overview: overview, onOpen: onOpen) }
                        .padding(16)
                }
            } else {
                nothing
            }
        }
        .frame(width: 420)
        .frame(minHeight: 120, maxHeight: 520)
        #endif
    }

    private var nothing: some View {
        Text("No chat is active")
            .textFont(15)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("fd.mainChat.live.empty")
    }
}

/// Opens the live view: a sheet on iPhone and iPad, a popover on the Mac.
struct MainChatLiveButton<Label: View>: View {
    @ViewBuilder let label: Label
    @State private var shown = false
    #if os(iOS)
    @State private var next: String?
    private static var height: CGFloat { 44 }
    #else
    private static var height: CGFloat { 32 }
    #endif

    var body: some View {
        Button { shown = true } label: {
            label.frame(minHeight: Self.height).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows every chat by state")
        #if os(iOS)
        // The chat opens once the sheet is gone: two transitions at once would fight.
        .sheet(isPresented: $shown, onDismiss: {
            if let id = next { next = nil; MainChatCenter.shared.openChat(id) }
        }) {
            MainChatLivePage { next = $0; shown = false }
        }
        #else
        .popover(isPresented: $shown, arrowEdge: .top) {
            MainChatLivePage { shown = false; MainChatCenter.shared.openChat($0) }
        }
        #endif
    }
}

/// Above the composer of the main chat: how many chats need the person, run or failed, and the
/// decisions the conversation does not show on its own (asked before the part that is loaded, or in a
/// chat open on another device).
struct MainChatComposerStack: View {
    let store: FondationStoreViewModel
    @State private var contentHeight: CGFloat = 1
    private var center: MainChatCenter { .shared }

    var body: some View {
        let rest = Self.unlisted(Array(center.requests.values), page: store.currentPage)
        VStack(spacing: 8) {
            if !rest.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(rest) { entry in
                            MainChatLine(status: .needsYou, title: entry.title, spoken: "\(entry.title), Needs you") { center.openChat(entry.threadId) }
                            MainChatRequestCard(item: entry.item, store: store)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: max(1, min(contentHeight, 320)))
                .padding(.horizontal, 14)
                #if os(macOS)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                #endif
                .environment(\.timelineStore, store)
            }
            if let counts = center.overview?.counts, let summary = MainChatWords.summary(counts) {
                MainChatStatusStrip(text: summary, needsYou: (counts["waiting"] ?? 0) > 0)
            }
        }
        #if os(iOS)
        .padding(.bottom, 8)
        #endif
    }

    /// Oldest first, without those an open entry of the page already shows.
    static func unlisted(_ requests: [ChildRequestEntry], page: TimelinePage?) -> [ChildRequestEntry] {
        guard let page, page.thread.id == MainChat.threadId else { return [] }
        let shown = Set(page.items.flatMap { $0.kind.updates?.all ?? [] }.filter(\.isOpen).compactMap(\.decision?.requestId))
        return requests.filter { !shown.contains($0.item.kind.requestId ?? "") }
            .sorted { ($0.item.createdAtMs, $0.id) < ($1.item.createdAtMs, $1.id) }
    }
}

/// The same capsule as the chat's status line (ThreadStatusStrip).
private struct MainChatStatusStrip: View {
    let text: String
    let needsYou: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        MainChatLiveButton {
            HStack(spacing: 6) {
                if needsYou { Circle().fill(FStatus.needsYouColor).frame(width: 7, height: 7) }
                Text(text).textFont(13, weight: .medium).monospacedDigit()
                Image(systemName: "chevron.up").textFont(10, weight: .semibold).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            // Opaque: it floats over the conversation (contrast, scenario G2).
            .background(Capsule().fill(Color(white: scheme == .dark ? 0.15 : 0.96)))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(scheme == .dark ? 0.14 : 0.1), lineWidth: 0.5))
        }
        .accessibilityLabel(text)
        .accessibilityIdentifier("fd.mainChat.status")
    }
}
