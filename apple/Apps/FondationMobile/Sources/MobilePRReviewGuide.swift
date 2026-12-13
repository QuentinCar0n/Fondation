import SwiftUI
import FondationKit

// [ios-pr] Guide de revue de T3 iOS (features/pull-requests/guide) : GuideNotice.tsx, GuideOutline.tsx,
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

/// T3 `guideNoticeState`.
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
                        .font(.system(size: 17)).foregroundStyle(failed ? T3M.danger : T3M.muted)
                    Text(compact ? n.title : "Review guide").font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg)
                }
                Text(n.description).font(.system(size: 14)).foregroundStyle(T3M.muted).lineSpacing(4)
                    .frame(maxWidth: .infinity, minHeight: compact ? nil : 100, alignment: .topLeading)
                    .padding(.top, 12).padding(.bottom, 16)
                HStack(spacing: 12) {
                    if guide.canWrite || busy || n.kind == .unavailable {
                        Button {
                            Task { if n.kind == .unavailable { await guide.refresh() } else { await guide.write() } }
                        } label: {
                            HStack(spacing: 8) {
                                if busy { ProgressView().controlSize(.small).tint(compact ? T3M.fg : T3M.screen) }
                                Text(n.action).font(.system(size: 15, weight: .semibold))
                            }
                            .foregroundStyle(compact ? T3M.fg : T3M.screen)
                            .padding(.horizontal, 18).frame(minHeight: 44)
                            .background(Capsule().fill(compact ? T3M.card : T3M.fg))
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                        .accessibilityLabel(n.action)
                    } else {
                        Text(n.kind == .failed ? "Reconnect or ask someone with write access to retry." : "Writing a guide requires a connection and write access.")
                            .font(.system(size: 12)).foregroundStyle(T3M.muted)
                    }
                    if n.kind == .writing, guide.data?.run?.tag == "Running", let s = guide.data?.run?.startedAt {
                        Text("Started \(Self.time(s))").font(.system(size: 12)).foregroundStyle(T3M.muted)
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 48)
            }
            .padding(compact ? 16 : 20)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(T3M.groupedCard))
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
                Text("Review guides are disabled for this server.").font(.system(size: 15)).foregroundStyle(T3M.fg)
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
                Text(guideMarkdown(s)).font(.system(size: 15)).foregroundStyle(T3M.fg).lineSpacing(4).padding(.bottom, 24)
            }
            ForEach(stops, id: \.offset) { i, stop in
                outlineStop(g, i, stop)
            }
            if !g.stops.isEmpty {
                HStack {
                    Spacer()
                    Button { route = MobileGuideStopRoute(position: 0, guideHeadSha: g.headSha, guideGeneratedAt: g.generatedAt) } label: {
                        Label("Start tour", systemImage: "arrow.right").labelStyle(.titleAndIcon)
                            .font(.system(size: 15, weight: .semibold)).foregroundStyle(T3M.fg).frame(minHeight: 44)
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
                Text(stopsText).font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg)
                Text(filesText).font(.system(size: 14)).foregroundStyle(T3M.muted)
            }
            Spacer()
            Menu {
                Toggle(isOn: $wordWrap) { Label("Word wrap", systemImage: "text.alignleft") }
                if canRewrite {
                    Button { Task { await guide.write() } } label: { Label("Rewrite guide", systemImage: "arrow.clockwise") }
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 18)).foregroundStyle(T3M.muted).frame(width: 44, height: 44)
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
                    Text("\(i + 1)").font(.system(size: 14, weight: .medium)).monospacedDigit().foregroundStyle(T3M.fg)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(T3M.groupedCard))
                        .overlay(Circle().strokeBorder(T3M.border, lineWidth: 1))
                    if i < g.stops.count - 1 { Rectangle().fill(T3M.borderSubtle).frame(width: 1).frame(minHeight: 20, maxHeight: .infinity) }
                }
                .frame(width: 32)
                VStack(alignment: .leading, spacing: 8) {
                    Text(stop.title).font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.fg).multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        if stop.attention != nil { Image(systemName: "eye").font(.system(size: 13)).foregroundStyle(T3M.warning) }
                        Text(stopPathsLabel(stop.filePaths))
                            .font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1)
                    }
                }
                .padding(.top, 2).padding(.bottom, 28)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(T3M.chevron).padding(.top, 8)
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
                    Text("Review guides are disabled for this server.").foregroundStyle(T3M.fg)
                } else if changed {
                    Text("This guide was rewritten. Go back to start the new tour.").foregroundStyle(T3M.fg)
                } else if let stop, let g {
                    MobileGuideNotice(guide: guide)
                    Text(stop.title).font(.system(size: 24, weight: .semibold)).foregroundStyle(T3M.fg).accessibilityAddTraits(.isHeader)
                    Text(guideMarkdown(stop.summary)).font(.system(size: 15)).foregroundStyle(T3M.fg).lineSpacing(4)
                    if let a = stop.attention {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 8) {
                                Image(systemName: "eye").font(.system(size: 15)).foregroundStyle(T3M.muted)
                                Text(a.label).font(.system(size: 14, weight: .semibold)).foregroundStyle(T3M.fg)
                            }
                            Text(guideMarkdown(a.note)).font(.system(size: 15)).foregroundStyle(T3M.fg)
                        }
                        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(T3M.groupedCard))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(T3M.border, lineWidth: 1))
                    }
                    if guide.data?.stale == true {
                        Text("Excerpts are hidden until the guide is rewritten for the current head.").font(.system(size: 14)).foregroundStyle(T3M.muted)
                    } else {
                        ForEach(Array(stop.excerpts.enumerated()), id: \.offset) { _, e in
                            MobileGuideExcerpt(excerpt: e, file: diff?.first { $0.path == e.path }, loading: diff == nil && diffError == nil, wordWrap: wordWrap, onOpen: onOpenFiles)
                        }
                    }
                    if let diffError { Text(diffError).font(.system(size: 14)).foregroundStyle(T3M.danger) }
                    if !stop.notes.isEmpty {
                        VStack(alignment: .leading, spacing: 16) {
                            Text("Notes on this stop").font(.system(size: 15, weight: .semibold)).foregroundStyle(T3M.fg)
                            ForEach(stop.letteredNotes, id: \.marker) { m in
                                HStack(alignment: .top, spacing: 12) {
                                    Text(m.marker).font(.system(size: 12, weight: .semibold)).foregroundStyle(T3M.fg)
                                        .frame(width: 28, height: 28).background(RoundedRectangle(cornerRadius: 8).fill(T3M.groupedCard))
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text(m.note.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(T3M.fg)
                                        Text("\(m.note.path.split(separator: "/").last.map(String.init) ?? m.note.path):\(m.note.line)").font(.system(size: 12)).foregroundStyle(T3M.muted)
                                        Text(guideMarkdown(m.note.body)).font(.system(size: 15)).foregroundStyle(T3M.fg)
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
                                        Image(systemName: "doc").foregroundStyle(T3M.muted)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(f.path).font(.system(size: 15)).foregroundStyle(T3M.fg).lineLimit(1).truncationMode(.middle)
                                            if let n = f.note, !n.isEmpty { Text(n).font(.system(size: 13)).foregroundStyle(T3M.muted) }
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(T3M.chevron)
                                    }
                                    .padding(.horizontal, 16).frame(minHeight: 52).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                if i < stop.files.count - 1 { Divider().padding(.leading, 44) }
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(T3M.groupedCard))
                    }
                    if !stop.questions.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Questions to consider").font(.system(size: 15, weight: .semibold)).foregroundStyle(T3M.fg)
                            ForEach(stop.questions, id: \.self) { q in Text(guideMarkdown(q)).font(.system(size: 15)).foregroundStyle(T3M.fg) }
                        }
                    }
                    footer(g, position: position)
                } else {
                    Text(guide.error ?? "Loading stop…").foregroundStyle(T3M.fg)
                }
            }
            .padding(16).padding(.bottom, 24)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(T3M.screen.ignoresSafeArea())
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
                catch { diffError = (error as? ActivityAPIError)?.message ?? error.localizedDescription }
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
                    Text(hasNext ? "Next · \(position + 2) of \(g.stops.count)" : "End of guide").font(.system(size: 12)).foregroundStyle(T3M.muted)
                    Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg).multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: hasNext ? "arrow.right" : "checkmark").font(.system(size: 18, weight: .semibold)).foregroundStyle(T3M.screen)
                    .frame(width: 44, height: 44).background(Circle().fill(T3M.fg))
            }
            .padding(.top, 20).padding(.bottom, 8)
            .overlay(alignment: .top) { Rectangle().fill(T3M.borderSubtle).frame(height: 1) }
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
                Text(guideMarkdown(excerpt.caption)).font(.system(size: 15)).foregroundStyle(T3M.fg)
            }
            VStack(spacing: 0) {
                Button(action: onOpen) {
                    HStack(spacing: 12) {
                        Text(excerpt.path).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("\(excerpt.start)–\(excerpt.end)").font(.system(size: 11)).foregroundStyle(T3M.muted)
                        Image(systemName: "arrow.up.right").font(.system(size: 13)).foregroundStyle(T3M.muted)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(excerpt.path) at line \(excerpt.start) in full diff")
                Rectangle().fill(T3M.borderSubtle).frame(height: 1)
                if rows.isEmpty {
                    Text(loading ? "Loading \(excerpt.path)…" : "\(excerpt.path):\(excerpt.start)–\(excerpt.end) is not in the loaded diff.")
                        .font(.system(size: 12)).foregroundStyle(T3M.muted).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(rows) { r in
                                HStack(spacing: 8) {
                                    Text((excerpt.side == "new" ? r.newLine : r.oldLine).map(String.init) ?? "").frame(width: 28, alignment: .trailing).foregroundStyle(T3M.muted)
                                    Text(r.content).foregroundStyle(T3M.fg).lineLimit(wordWrap ? nil : 1).fixedSize(horizontal: !wordWrap, vertical: false)
                                }
                                .font(.system(size: 12, design: .monospaced))
                                .padding(.horizontal, 8).frame(minHeight: 20, alignment: .leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(r.kind == "add" ? T3.added.opacity(0.14) : (r.kind == "del" ? T3.removed.opacity(0.14) : .clear))
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(T3M.borderSubtle, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
