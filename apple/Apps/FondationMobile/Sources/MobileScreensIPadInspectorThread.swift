import FondationKit
import SwiftUI

// [ios-screens] Fil ouvert dans le volet inspecteur iPad iOS :
// - thread-inspector-navigation.ts / useOpenThreadInspector : là où la vue partagée a un inspecteur, un
//   sous-agent (ou un autre fil ouvert depuis le fil) s'ouvre dans l'inspecteur au lieu de remplacer le fil ;
// - thread-inspector-header.tsx : dans le volet, AppBar avec le titre, le sous-titre et l'action
//   "Maximize thread" ; en plein écran (ThreadInspectorFullscreen), SheetHeader avec "Close thread".
// Réglage de test : FONDATION_INSPECTOR_THREAD=<id> ouvre ce fil dans l'inspecteur au lancement.

@MainActor @Observable
final class MobileScreensInspectorThread {
    static let shared = MobileScreensInspectorThread()
    /// Fil montré dans le volet inspecteur.
    var threadId: String?
    /// Fil agrandi en plein écran ("Maximize thread").
    var fullscreenId: String?
    /// Vrai quand le fil affiché a un inspecteur ancré (iPad, vue partagée).
    var available = false

    init() {
        if let t = UserDefaults.standard.string(forKey: "FONDATION_INSPECTOR_THREAD"), !t.isEmpty { threadId = t }
    }

    /// Ouvre `id` dans l'inspecteur ; faux si la vue n'en a pas (l'appelant ouvre alors le fil lui-même).
    func open(_ id: String) -> Bool {
        guard available else { return false }
        threadId = id
        return true
    }
}

/// thread-inspector-header.tsx
struct MobileScreensThreadInspectorHeader: View {
    enum Presentation {
        case pane(onMaximize: () -> Void, onBack: (() -> Void)?)
        case fullscreen(onClose: () -> Void)
    }
    let title: String
    let subtitle: String
    let presentation: Presentation

    var body: some View {
        HStack(spacing: 8) {
            if case .pane(_, let onBack?) = presentation {
                iconButton("chevron.left", label: "Back", action: onBack)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(title.isEmpty ? "Chat" : title).textFont(16, weight: .bold).foregroundStyle(MStyle.fg).lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle).textFont(12).foregroundStyle(MStyle.muted).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            switch presentation {
            case .pane(let onMaximize, _):
                iconButton("arrow.up.left.and.arrow.down.right", label: "Maximize chat", action: onMaximize)
            case .fullscreen(let onClose):
                iconButton("xmark", label: "Close chat", action: onClose)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 56)
    }

    private func iconButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).glyphFont(15, weight: .medium).foregroundStyle(MStyle.fg)
                .frame(width: 40, height: 40)
                .mobileScreensGlass(Circle(), interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Lecture d'un fil dans l'inspecteur ou en plein écran (GET api/threads/<id>).
struct MobileScreensInspectorThreadView: View {
    @Bindable var store: FondationStoreViewModel
    let threadId: String
    let presentation: MobileScreensThreadInspectorHeader.Presentation
    @Environment(\.timelineReplyScale) private var replyScale
    @State private var followed = FollowedThread()
    @State private var attempt = 0

    var body: some View {
        VStack(spacing: 0) {
            MobileScreensThreadInspectorHeader(title: title, subtitle: subtitle, presentation: presentation)
            Rectangle().fill(MStyle.border).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let page {
                        let rows = page.items.filter(Self.isShown)
                        if rows.isEmpty {
                            Text("Nothing in this chat yet.").textFont(14).foregroundStyle(MStyle.muted)
                        }
                        ForEach(rows) { row($0) }
                        FollowedLiveRow(page: page, store: store)
                    } else if followed.failed {
                        Text("Couldn't load this chat.").textFont(14).foregroundStyle(MStyle.muted)
                        Button("Try again") { attempt += 1 }.textFont(14, weight: .semibold)
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 24)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            .flatTimeline(page, store: store)
        }
        .background(MStyle.screen.ignoresSafeArea())
        .task(id: Follow(key: FollowedThread.Key(threadId: threadId, summary: listed), attempt: attempt)) {
            await followed.follow(threadId, store: store)
        }
    }

    private struct Follow: Equatable {
        let key: FollowedThread.Key
        let attempt: Int
    }

    /// This chat's page. The one of the chat shown before is not drawn under another title.
    private var page: TimelinePage? { followed.page.flatMap { $0.thread.id == threadId ? $0 : nil } }
    private var listed: ThreadSummary? { store.shell?.activeThreads.first { $0.id == threadId } }

    /// The messages with words, and every step, request and card of the chat.
    static func isShown(_ item: TurnItem) -> Bool {
        MobileLinkedThreadView.isReadingRow(item)
            || !["user_message", "assistant_message", "checkpoint", "thread_created", "unknown"].contains(item.kind.type)
    }

    private var summary: ThreadSummary? {
        listed ?? page?.thread
    }

    private var title: String {
        guard let t = summary else { return "" }
        return t.linkOrigin == "delegate" ? AgentRunText.cleanTitle(t.title, role: nil) : t.title
    }

    /// The size of the messages of the chat next to it.
    private var messageSize: CGFloat { ReadingMetrics.mobileMessage * replyScale }

    private var subtitle: String {
        guard let t = summary else { return "" }
        return [store.shell?.projects.first { $0.id == t.projectId }?.name, store.shell?.environment.name]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder private func row(_ item: TurnItem) -> some View {
        switch item.kind.type {
        case "media":
            MediaItemCard(item: item).environment(\.mediaHost, store.baseURL)
        case "user_message":
            HStack {
                Spacer(minLength: 32)
                Text(HealthSummaryAttachment.extract(item.kind.text ?? "").rest).textFont(messageSize).foregroundStyle(MStyle.fg)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(MStyle.chip, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        case "assistant_message":
            MarkdownView(item.kind.text ?? "", textSize: messageSize)
        default:
            // The rows of the chat itself: they open, and a request is answered here.
            FollowedThreadItem(item: item, store: store)
        }
    }
}

/// Volet inspecteur montrant un fil, avec l'hôte du plein écran.
struct MobileScreensInspectorThreadPane: View {
    @Bindable var store: FondationStoreViewModel
    let threadId: String
    private let state = MobileScreensInspectorThread.shared

    var body: some View {
        MobileScreensInspectorThreadView(store: store, threadId: threadId,
                                         presentation: .pane(onMaximize: { state.fullscreenId = threadId }, onBack: nil))
    }
}

/// ThreadInspectorFullscreen : le fil agrandi, fermé par "Close thread".
struct MobileScreensInspectorThreadFullscreenHost: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    @Bindable private var state = MobileScreensInspectorThread.shared

    init(store: FondationStoreViewModel) { self.store = store }

    func body(content: Content) -> some View {
        content.fullScreenCover(item: Binding(get: { state.fullscreenId.map(MobileScreensInspectorThreadItem.init) },
                                              set: { state.fullscreenId = $0?.id })) { item in
            MobileScreensInspectorThreadView(store: store, threadId: item.id,
                                             presentation: .fullscreen(onClose: { state.fullscreenId = nil }))
                .mobileColorScheme()
        }
    }
}

private struct MobileScreensInspectorThreadItem: Identifiable {
    let id: String
}
