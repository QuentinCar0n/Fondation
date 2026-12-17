import FondationKit
import SwiftUI

// [ios-screens] Fil ouvert dans le volet inspecteur iPad, comme T3 iOS :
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
                Text(title.isEmpty ? "Thread" : title).font(.system(size: 16, weight: .bold)).foregroundStyle(T3M.fg).lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            switch presentation {
            case .pane(let onMaximize, _):
                iconButton("arrow.up.left.and.arrow.down.right", label: "Maximize thread", action: onMaximize)
            case .fullscreen(let onClose):
                iconButton("xmark", label: "Close thread", action: onClose)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 56)
    }

    private func iconButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium)).foregroundStyle(T3M.fg)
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
    @State private var page: TimelinePage?
    @State private var failed = false

    var body: some View {
        VStack(spacing: 0) {
            MobileScreensThreadInspectorHeader(title: title, subtitle: subtitle, presentation: presentation)
            Rectangle().fill(T3M.border).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let page {
                        let rows = page.items.filter(MobileLinkedThreadView.isReadingRow)
                        if rows.isEmpty {
                            Text("Nothing in this thread yet.").font(.system(size: 14)).foregroundStyle(T3M.muted)
                        }
                        ForEach(rows) { row($0) }
                    } else if failed {
                        Text("Couldn't load this thread.").font(.system(size: 14)).foregroundStyle(T3M.muted)
                        Button("Try again") { Task { await load() } }.font(.system(size: 14, weight: .semibold))
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 24)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
        }
        .background(T3M.screen.ignoresSafeArea())
        .task(id: threadId) { await load() }
    }

    private var summary: ThreadSummary? {
        page?.thread ?? store.shell?.activeThreads.first { $0.id == threadId }
    }

    private var title: String { summary?.title ?? "" }

    private var subtitle: String {
        guard let t = summary else { return "" }
        return [store.shell?.projects.first { $0.id == t.projectId }?.name, store.shell?.environment.name]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder private func row(_ item: TurnItem) -> some View {
        switch item.kind.type {
        case "user_message":
            HStack {
                Spacer(minLength: 32)
                Text(HealthSummaryAttachment.extract(item.kind.text ?? "").rest).font(.system(size: 15)).foregroundStyle(T3M.fg)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(T3.hex(0x1F1F1F), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        case "assistant_message":
            MarkdownView(item.kind.text ?? "", fontSize: 15)
        default:
            Text(MobileLinkedThreadView.summary(item))
                .font(.system(size: 12, design: .monospaced)).foregroundStyle(T3M.muted).lineLimit(1)
        }
    }

    private func load() async {
        failed = false
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)")
        guard let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let p = try? JSONDecoder().decode(TimelinePage.self, from: data) else {
            if page == nil { failed = true }
            return
        }
        page = p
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
                .preferredColorScheme(.dark)
        }
    }
}

private struct MobileScreensInspectorThreadItem: Identifiable {
    let id: String
}
