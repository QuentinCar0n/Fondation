import SwiftUI
import FondationKit

// [ios-pr] Guide de revue iOS (features/pull-requests/guide) : GuideNotice.tsx, GuideOutline.tsx,
// PullRequestGuideScreen.tsx (PullRequestGuideContent + PullRequestGuideStopScreen), ReviewGuideExcerpt.tsx,
// reviewGuideState.ts. Les données viennent du moteur `review_guide.rs` du démon (FondationKit ReviewGuideController).

struct MobileGuideStopRoute: Hashable, Identifiable {
    var id: String { "\(guideHeadSha):\(guideGeneratedAt):\(position)" }
    let position: Int
    let guideHeadSha: String
    let guideGeneratedAt: String
}

private func guideMarkdown(_ s: String) -> AttributedString {
    (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible))) ?? AttributedString(s)
}

/// `guideNoticeState`.
struct MobileGuideNoticeState {
    enum Kind { case writing, failed, unavailable, loading, stale, ready, empty }
    let kind: Kind
    let title: String
    let description: String
    let action: String

    @MainActor init(_ g: ReviewGuideController) {
        let guide = g.data?.guide
        if g.running && g.error == nil {
            self.init(.writing, "Rewriting guide",
                      guide != nil ? "You can keep reading this guide while the agent writes the update."
                                   : "An agent is reading the change and writing the tour. You can leave and come back when it’s ready.",
                      guide != nil ? "Rewriting…" : "Writing guide…")
        } else if let e = g.startError ?? g.data?.failure {
            self.init(.failed, "Could not write guide", e, "Try again")
        } else if let e = g.error {
            self.init(.unavailable, "Could not refresh guide", e, "Try again")
        } else if g.data == nil {
            self.init(.loading, "Review guide", "Checking for a saved guide…", "Loading guide…")
        } else if g.data?.stale == true {
            self.init(.stale, "New changes since this guide", "You can read the previous guide, or rewrite it for the latest changes.", "Rewrite guide")
        } else {
            self.init(guide != nil ? .ready : .empty, "Review guide",
                      "Get a tour of the change, with code excerpts and notes on what needs a closer look.", "Write guide")
        }
    }
    private init(_ k: Kind, _ t: String, _ d: String, _ a: String) { kind = k; title = t; description = d; action = a }
}

/// GuideNotice.tsx
struct MobileGuideNotice: View {
    @Bindable var guide: ReviewGuideController
    var body: some View {
        let n = MobileGuideNoticeState(guide)
        if n.kind != .ready {
            let compact = guide.data?.guide != nil
            let failed = n.kind == .failed || n.kind == .unavailable
            let busy = n.kind == .loading || n.kind == .writing
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: failed ? "exclamationmark.circle" : (busy ? "clock" : "list.number"))
                        .font(.scaled(17)).foregroundStyle(failed ? MStyle.danger : MStyle.muted)
                    Text(compact ? n.title : "Review guide").font(.scaled(16, weight: .semibold)).foregroundStyle(MStyle.fg)
                }
                Text(n.description).font(.scaled(14)).foregroundStyle(MStyle.muted).lineSpacing(4)
                    .frame(maxWidth: .infinity, minHeight: compact ? nil : 100, alignment: .topLeading)
                    .padding(.top, 12).padding(.bottom, 16)
                HStack(spacing: 12) {
                    if guide.canWrite || busy || n.kind == .unavailable {
                        Button {
                            Task { if n.kind == .unavailable { await guide.refresh() } else { await guide.write() } }
                        } label: {
                            HStack(spacing: 8) {
                                if busy { ProgressView().controlSize(.small).tint(compact ? MStyle.fg : MStyle.screen) }
                                Text(n.action).font(.scaled(15, weight: .semibold))
                            }
                            .foregroundStyle(compact ? MStyle.fg : MStyle.screen)
                            .padding(.horizontal, 18).frame(minHeight: 44)
                            .background(Capsule().fill(compact ? MStyle.card : MStyle.fg))
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                        .accessibilityLabel(n.action)
                    } else {
                        Text(n.kind == .failed ? "Reconnect or ask someone with write access to retry." : "Writing a guide requires a connection and write access.")
                            .font(.scaled(12)).foregroundStyle(MStyle.muted)
                    }
                    if n.kind == .writing, guide.data?.run?.tag == "Running", let s = guide.data?.run?.startedAt {
                        Text("Started \(Self.time(s))").font(.scaled(12)).foregroundStyle(MStyle.muted)
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 48)
            }
            .padding(compact ? 16 : 20)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(MStyle.groupedCard))
            .padding(.bottom, compact ? 20 : 0)
            .accessibilityElement(children: .contain)
        }
    }

    static func time(_ iso: String) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let d = f.date(from: iso) ?? ISO8601DateFormatter().date(from: iso) else { return "" }
        return d.formatted(date: .omitted, time: .shortened)
    }
}

/// PullRequestGuideContent : la section « Guide » du détail de PR.
struct MobilePRGuideContent: View {
    @Bindable var store: FondationStoreViewModel
    @Bindable var guide: ReviewGuideController
    let detail: MobilePullRequestDetail?
    var onOpenFiles: () -> Void
    var onFinishReview: (() -> Void)?
    @State private var route: MobileGuideStopRoute?
    @AppStorage("mobile.pr.codeWordBreak") private var wordWrap = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !guide.enabled {
                Text("Review guides are disabled for this server.").font(.scaled(15)).foregroundStyle(MStyle.fg)
            } else {
                MobileGuideNotice(guide: guide)
                if let g = guide.guide { outline(g) }
            }
        }
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .navigationDestination(item: $route) { r in
            MobilePRGuideStopScreen(store: store, guide: guide, detail: detail, route: r,
                                    onOpenFiles: onOpenFiles, onFinishReview: onFinishReview, onFinishTour: { route = nil })
        }
    }

    /// GuideOutline.tsx
    private func outline(_ g: ReviewGuide) -> some View {
        // Découpé en sous-vues : chaque fonction est vérifiée séparément (temps de type-check Xcode 26).
        let stops: [(offset: Int, element: ReviewGuideStop)] = Array(g.stops.enumerated())
        return VStack(alignment: .leading, spacing: 0) {
            outlineHeader(g)
            if let s = g.stops.first?.summary, !s.isEmpty {
                Text(guideMarkdown(s)).font(.scaled(15)).foregroundStyle(MStyle.fg).lineSpacing(4).padding(.bottom, 24)
            }
            ForEach(stops, id: \.offset) { i, stop in
                outlineStop(g, i, stop)
            }
            if !g.stops.isEmpty {
                HStack {
                    Spacer()
                    Button { route = MobileGuideStopRoute(position: 0, guideHeadSha: g.headSha, guideGeneratedAt: g.generatedAt) } label: {
                        Label("Start tour", systemImage: "arrow.right").labelStyle(.titleAndIcon)
                            .font(.scaled(15, weight: .semibold)).foregroundStyle(MStyle.fg).frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Start tour")
                }
            }
        }
    }

    private func outlineHeader(_ g: ReviewGuide) -> some View {
        let files = Set(g.stops.flatMap(\.filePaths))
        let canRewrite: Bool = guide.canWrite && !guide.running && guide.data?.stale != true && guide.startError == nil && guide.error == nil
        let stopsText: String = g.stops.count == 1 ? "1 stop" : "\(g.stops.count) stops"
        let filesText: String = files.count == 1 ? "through 1 file" : "through \(files.count) files"
        return HStack {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(stopsText).font(.scaled(16, weight: .semibold)).foregroundStyle(MStyle.fg)
                Text(filesText).font(.scaled(14)).foregroundStyle(MStyle.muted)
            }
            Spacer()
            Menu {
                Toggle(isOn: $wordWrap) { Label("Word wrap", systemImage: "text.alignleft") }
                if canRewrite {
                    Button { Task { await guide.write() } } label: { Label("Rewrite guide", systemImage: "arrow.clockwise") }
                }
            } label: {
                Image(systemName: "ellipsis").font(.scaled(18)).foregroundStyle(MStyle.muted).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Guide options")
        }
        .padding(.bottom, 20)
    }

    private func stopPathsLabel(_ paths: [String]) -> String {
        let first: String = paths.first.map { String($0.split(separator: "/").last ?? "") } ?? "Context"
        let more: String = paths.count > 1 ? " +\(paths.count - 1)" : ""
        return first + more
    }

    private func outlineStop(_ g: ReviewGuide, _ i: Int, _ stop: ReviewGuideStop) -> some View {
        Button { route = MobileGuideStopRoute(position: i, guideHeadSha: g.headSha, guideGeneratedAt: g.generatedAt) } label: {
            HStack(alignment: .top, spacing: 16) {
                VStack(spacing: 0) {
                    Text("\(i + 1)").font(.scaled(14, weight: .medium)).monospacedDigit().foregroundStyle(MStyle.fg)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(MStyle.groupedCard))
                        .overlay(Circle().strokeBorder(MStyle.border, lineWidth: 1))
                    if i < g.stops.count - 1 { Rectangle().fill(MStyle.borderSubtle).frame(width: 1).frame(minHeight: 20, maxHeight: .infinity) }
                }
                .frame(width: 32)
                VStack(alignment: .leading, spacing: 8) {
                    Text(stop.title).font(.scaled(16, weight: .medium)).foregroundStyle(MStyle.fg).multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        if stop.attention != nil { Image(systemName: "eye").font(.scaled(13)).foregroundStyle(MStyle.warning) }
                        Text(stopPathsLabel(stop.filePaths))
                            .font(.scaled(12)).foregroundStyle(MStyle.muted).lineLimit(1)
                    }
                }
                .padding(.top, 2).padding(.bottom, 28)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.scaled(12, weight: .semibold)).foregroundStyle(MStyle.chevron).padding(.top, 8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Stop \(i + 1): \(stop.title)")
    }
}

/// PullRequestGuideStopScreen
struct MobilePRGuideStopScreen: View {
    @Bindable var store: FondationStoreViewModel
    @Bindable var guide: ReviewGuideController
    let detail: MobilePullRequestDetail?
    let route: MobileGuideStopRoute
    var onOpenFiles: () -> Void
    var onFinishReview: (() -> Void)?
    var onFinishTour: () -> Void
    @State private var next: MobileGuideStopRoute?
    @State private var diff: [DiffFile]?
    @State private var diffError: String?
    @AppStorage("mobile.pr.codeWordBreak") private var wordWrap = false

    var body: some View {
        let g = guide.guide
        let total = g?.stops.count
        let position = max(0, min(route.position, (total ?? 1) - 1))
        let stop = g?.stops[safe: position]
        let changed = g != nil && (g?.headSha != route.guideHeadSha || g?.generatedAt != route.guideGeneratedAt)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !guide.enabled {
                    Text("Review guides are disabled for this server.").foregroundStyle(MStyle.fg)
                } else if changed {
                    Text("This guide was rewritten. Go back to start the new tour.").foregroundStyle(MStyle.fg)
                } else if let stop, let g {
                    MobileGuideNotice(guide: guide)
                    Text(stop.title).font(.scaled(24, weight: .semibold)).foregroundStyle(MStyle.fg).accessibilityAddTraits(.isHeader)
                    Text(guideMarkdown(stop.summary)).font(.scaled(15)).foregroundStyle(MStyle.fg).lineSpacing(4)
                    if let a = stop.attention {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 8) {
                                Image(systemName: "eye").font(.scaled(15)).foregroundStyle(MStyle.muted)
                                Text(a.label).font(.scaled(14, weight: .semibold)).foregroundStyle(MStyle.fg)
                            }
                            Text(guideMarkdown(a.note)).font(.scaled(15)).foregroundStyle(MStyle.fg)
                        }
                        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(MStyle.groupedCard))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(MStyle.border, lineWidth: 1))
                    }
                    if guide.data?.stale == true {
                        Text("Excerpts are hidden until the guide is rewritten for the current head.").font(.scaled(14)).foregroundStyle(MStyle.muted)
                    } else {
                        ForEach(Array(stop.excerpts.enumerated()), id: \.offset) { _, e in
                            MobileGuideExcerpt(excerpt: e, file: diff?.first { $0.path == e.path }, loading: diff == nil && diffError == nil, wordWrap: wordWrap, onOpen: onOpenFiles)
                        }
                    }
                    if let diffError { Text(diffError).font(.scaled(14)).foregroundStyle(MStyle.danger) }
                    if !stop.notes.isEmpty {
                        VStack(alignment: .leading, spacing: 16) {
                            Text("Notes on this stop").font(.scaled(15, weight: .semibold)).foregroundStyle(MStyle.fg)
                            ForEach(stop.letteredNotes, id: \.marker) { m in
                                HStack(alignment: .top, spacing: 12) {
                                    Text(m.marker).font(.scaled(12, weight: .semibold)).foregroundStyle(MStyle.fg)
                                        .frame(width: 28, height: 28).background(RoundedRectangle(cornerRadius: 8).fill(MStyle.groupedCard))
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text(m.note.title).font(.scaled(15, weight: .semibold)).foregroundStyle(MStyle.fg)
                                        Text("\(m.note.path.split(separator: "/").last.map(String.init) ?? m.note.path):\(m.note.line)").font(.scaled(12)).foregroundStyle(MStyle.muted)
                                        Text(guideMarkdown(m.note.body)).font(.scaled(15)).foregroundStyle(MStyle.fg)
                                    }
                                }
                            }
                        }
                    }
                    if !stop.files.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(Array(stop.files.enumerated()), id: \.offset) { i, f in
                                Button(action: onOpenFiles) {
                                    HStack(spacing: 12) {
                                        Image(systemName: "doc").foregroundStyle(MStyle.muted)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(f.path).font(.scaled(15)).foregroundStyle(MStyle.fg).lineLimit(1).truncationMode(.middle)
                                            if let n = f.note, !n.isEmpty { Text(n).font(.scaled(13)).foregroundStyle(MStyle.muted) }
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.scaled(12, weight: .semibold)).foregroundStyle(MStyle.chevron)
                                    }
                                    .padding(.horizontal, 16).frame(minHeight: 52).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                if i < stop.files.count - 1 { Divider().padding(.leading, 44) }
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(MStyle.groupedCard))
                    }
                    if !stop.questions.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Questions to consider").font(.scaled(15, weight: .semibold)).foregroundStyle(MStyle.fg)
                            ForEach(stop.questions, id: \.self) { q in Text(guideMarkdown(q)).font(.scaled(15)).foregroundStyle(MStyle.fg) }
                        }
                    }
                    footer(g, position: position)
                } else {
                    Text(guide.error ?? "Loading stop…").foregroundStyle(MStyle.fg)
                }
            }
            .padding(16).padding(.bottom, 24)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(MStyle.screen.ignoresSafeArea())
        .navigationTitle("Stop \(route.position + 1) of \(total.map(String.init) ?? "…")")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu { Toggle(isOn: $wordWrap) { Label("Word wrap", systemImage: "text.alignleft") } } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel("Guide options")
            }
        }
        .navigationDestination(item: $next) { r in
            MobilePRGuideStopScreen(store: store, guide: guide, detail: detail, route: r, onOpenFiles: onOpenFiles, onFinishReview: onFinishReview, onFinishTour: onFinishTour)
        }
        .task {
            if diff == nil {
                do { diff = try await store.fetchPullRequestDiff(projectId: guide.projectId, number: guide.number) }
                catch { diffError = (error as? ActivityAPIError)?.message ?? FondationErrorText.describe(error) }
            }
        }
    }

    private func footer(_ g: ReviewGuide, position: Int) -> some View {
        let hasNext = position < g.stops.count - 1
        let canReview = onFinishReview != nil && detail?.headSha == route.guideHeadSha
        let title = hasNext ? g.stops[position + 1].title : (canReview ? "Finish review" : "Finish tour")
        return Button {
            if hasNext { next = MobileGuideStopRoute(position: position + 1, guideHeadSha: route.guideHeadSha, guideGeneratedAt: route.guideGeneratedAt) }
            else if canReview { onFinishTour(); onFinishReview?() }
            else { onFinishTour() }
        } label: {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(hasNext ? "Next · \(position + 2) of \(g.stops.count)" : "End of guide").font(.scaled(12)).foregroundStyle(MStyle.muted)
                    Text(title).font(.scaled(16, weight: .semibold)).foregroundStyle(MStyle.fg).multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: hasNext ? "arrow.right" : "checkmark").font(.scaled(18, weight: .semibold)).foregroundStyle(MStyle.screen)
                    .frame(width: 44, height: 44).background(Circle().fill(MStyle.fg))
            }
            .padding(.top, 20).padding(.bottom, 8)
            .overlay(alignment: .top) { Rectangle().fill(MStyle.borderSubtle).frame(height: 1) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 8)
        .accessibilityLabel(hasNext ? "Next stop" : (canReview ? "Finish review" : "Finish tour"))
    }
}

/// ReviewGuideExcerpt.tsx
struct MobileGuideExcerpt: View {
    let excerpt: ReviewGuideExcerpt
    let file: DiffFile?
    let loading: Bool
    let wordWrap: Bool
    let onOpen: () -> Void

    var body: some View {
        let rows = excerpt.rows(in: file)
        VStack(alignment: .leading, spacing: 12) {
            if !excerpt.caption.trimmingCharacters(in: .whitespaces).isEmpty {
                Text(guideMarkdown(excerpt.caption)).font(.scaled(15)).foregroundStyle(MStyle.fg)
            }
            VStack(spacing: 0) {
                Button(action: onOpen) {
                    HStack(spacing: 12) {
                        Text(excerpt.path).font(.scaled(12)).foregroundStyle(MStyle.muted).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("\(excerpt.start)–\(excerpt.end)").font(.scaled(11)).foregroundStyle(MStyle.muted)
                        Image(systemName: "arrow.up.right").font(.scaled(13)).foregroundStyle(MStyle.muted)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(excerpt.path) at line \(excerpt.start) in full diff")
                Rectangle().fill(MStyle.borderSubtle).frame(height: 1)
                if rows.isEmpty {
                    Text(loading ? "Loading \(excerpt.path)…" : "\(excerpt.path):\(excerpt.start)–\(excerpt.end) is not in the loaded diff.")
                        .font(.scaled(12)).foregroundStyle(MStyle.muted).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(rows) { r in
                                HStack(spacing: 8) {
                                    Text((excerpt.side == "new" ? r.newLine : r.oldLine).map(String.init) ?? "").frame(width: 28, alignment: .trailing).foregroundStyle(MStyle.muted)
                                    Text(r.content).foregroundStyle(MStyle.fg).lineLimit(wordWrap ? nil : 1).fixedSize(horizontal: !wordWrap, vertical: false)
                                }
                                .font(.scaled(12, design: .monospaced))
                                .padding(.horizontal, 8).frame(minHeight: 20, alignment: .leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(r.kind == "add" ? FStyle.added.opacity(0.14) : (r.kind == "del" ? FStyle.removed.opacity(0.14) : .clear))
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(MStyle.borderSubtle, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
