import SwiftUI
import FondationKit

// Guide tab of a pull request (T3 desktop `PullRequestGuideTab`): the "Review tour" list on the
// left, one stop in the middle (title, summary, "look closely" callout, excerpts with lettered
// notes, files, questions, Next), and the empty, writing, failed, stale and rewriting states.
// The guide comes from the daemon's review guide engine (`review_guide.rs`).

enum ReviewGuidePrefsSync {
    /// Sends the Source control settings that drive the engine (T3 server settings).
    static func push(_ store: FondationStoreViewModel) async {
        let d = UserDefaults.standard
        func model(_ on: String, _ key: String) -> String? {
            guard d.bool(forKey: on), let v = d.string(forKey: key), !v.isEmpty else { return nil }
            return v
        }
        let s = ReviewGuideSettings(
            enabled: d.object(forKey: Pref.reviewGuides) == nil ? true : d.bool(forKey: Pref.reviewGuides),
            model: model(Pref.reviewModelOn, Pref.reviewModel),
            writerModel: model(Pref.writerModelOn, Pref.writerModel),
            instructions: d.string(forKey: Pref.reviewInstructions) ?? ""
        )
        _ = try? await store.saveReviewGuideSettings(s)
    }
}

struct PullRequestGuideTab: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var guide: ReviewGuideController
    let diff: [DiffFile]?
    let diffError: String?
    let loadDiff: () async -> Void
    var onOpenFile: (String) -> Void = { _ in }
    var onFinish: (() -> Void)?
    /// T3 `onAskAboutStop` : ouvre un fil sur ce point du guide, avec la question choisie (vide : question libre).
    var onAsk: ((ReviewGuideStop, Int, String) -> Void)?

    @State private var position = 0
    @State private var seen: Set<Int> = []

    var body: some View {
        Group {
            if let g = guide.guide {
                tour(g)
            } else if guide.isPending && guide.data == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 192)
            } else {
                emptyState
            }
        }
        .task { if diff == nil { await loadDiff() } }
    }

    // MARK: States

    private var failure: String? { guide.startError ?? guide.data?.failure }

    private func writeButton(_ title: String, small: Bool) -> some View {
        Button { Task { await guide.write() } } label: {
            HStack(spacing: 6) {
                if guide.running { ProgressView().controlSize(.mini) } else { Image(systemName: "list.number").font(.system(size: 12)) }
                Text(guide.running ? "Reading the change..." : title).font(.system(size: small ? 12 : 13, weight: .medium))
            }
            .foregroundStyle(AU.fg(scheme))
            .padding(.horizontal, 10).frame(height: small ? 24 : 28)
            .modifier(AUControlChrome())
        }
        .buttonStyle(.plain)
        .disabled(guide.running)
        .accessibilityLabel(guide.running ? "Reading the change..." : title)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Text(guide.running ? "Writing a review guide" : (failure == nil ? "No review guide yet" : "Could not write a review guide"))
                .font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
            Text(guide.running
                 ? (guide.error ?? "An agent is reading the change. A large one takes a few minutes. You can leave; you will be told when it is ready.")
                 : (failure == nil
                    ? (guide.error ?? "A guide is a tour of the change: stops through the code in reading order, with the calls only a maintainer can make.")
                    : "Check the review guide model in Settings → Source control & issues."))
                .font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                .multilineTextAlignment(.center).frame(maxWidth: 448)
            if guide.canWrite { writeButton(failure == nil ? "Write guide" : "Try again", small: true).padding(.top, 4) }
            if let failure, !guide.running { TechnicalDetails(detail: failure) }
        }
        .padding(.horizontal, 16).padding(.vertical, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var banner: some View {
        let stale = guide.data?.stale == true
        if stale || failure != nil || guide.running {
            HStack(alignment: .top, spacing: 10) {
                if guide.running { ProgressView().controlSize(.mini) } else {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(T3.hex(0xF59E0B))
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(guide.running ? "Rewriting this guide. You will be told when the new one is ready."
                         : (failure == nil ? "Written before the latest push." : "Could not rewrite this guide. Check the review guide model in Settings → Source control."))
                        .font(.system(size: 13)).foregroundStyle(AU.fg(scheme))
                    if let failure, !guide.running { TechnicalDetails(detail: failure, alignLeading: true) }
                }
                Spacer(minLength: 8)
                if !guide.running && guide.canWrite { writeButton("Rewrite", small: true) }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill((guide.running ? AU.blue : T3.hex(0xF59E0B)).opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder((guide.running ? AU.blue : T3.hex(0xF59E0B)).opacity(0.3), lineWidth: 1))
        }
    }

    // MARK: Tour

    private func tour(_ g: ReviewGuide) -> some View {
        let pos = min(position, max(g.stops.count - 1, 0))
        return ScrollView {
            HStack(alignment: .top, spacing: 24) {
                tourList(g, position: pos)
                    .frame(width: 256, alignment: .leading)
                VStack(alignment: .leading, spacing: 16) {
                    banner
                    if diffError != nil {
                        Text("The diff could not be loaded, so excerpts are missing: \(diffError ?? "")")
                            .font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                    }
                    if g.stops.isEmpty {
                        Text("This change has no files to tour.").font(.system(size: 13)).foregroundStyle(AU.muted(scheme))
                    } else {
                        stopView(g, index: pos).id(pos)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16).padding(.vertical, 16)
            .frame(maxWidth: 1600)
            .frame(maxWidth: .infinity)
        }
        .background(KeyStepper(onStep: { step(g, $0) }))
        .onAppear { seen.insert(pos) }
    }

    private func step(_ g: ReviewGuide, _ delta: Int) {
        let next = max(0, min(position + delta, g.stops.count - 1))
        position = next
        seen.insert(next)
    }

    private func select(_ i: Int) { position = i; seen.insert(i) }

    private func tourList(_ g: ReviewGuide, position pos: Int) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("\(seen.count) of \(g.stops.count) read")
                .font(.system(size: 12)).monospacedDigit().foregroundStyle(AU.muted(scheme))
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(g.stops.enumerated()), id: \.offset) { i, stop in
                    Button { select(i) } label: {
                        HStack(alignment: .top, spacing: 8) {
                            ZStack {
                                Circle().strokeBorder(AU.controlBorder(scheme), lineWidth: 1)
                                if seen.contains(i) && i != pos {
                                    Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(AU.muted(scheme))
                                        .accessibilityLabel("Stop \(i + 1), read")
                                } else {
                                    Text("\(i + 1)").font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(AU.fg(scheme))
                                }
                            }
                            .frame(width: 20, height: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(stop.title).font(.system(size: 13)).foregroundStyle(AU.fg(scheme))
                                    .multilineTextAlignment(.leading)
                                HStack(spacing: 6) {
                                    if stop.attention != nil {
                                        Text("Look closely").font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(T3.hex(0xB45309))
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(Capsule().fill(T3.hex(0xF59E0B).opacity(0.15)))
                                    }
                                    Text(stop.subline).font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(i == pos ? AU.controlBg(scheme).opacity(3) : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop \(i + 1): \(stop.title)")
                    .accessibilityAddTraits(i == pos ? .isSelected : [])
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Review tour")
    }

    private func stopView(_ g: ReviewGuide, index: Int) -> some View {
        let stop = g.stops[index]
        let excerpted = Set(stop.excerpts.map(\.path))
        let others = stop.files.filter { !excerpted.contains($0.path) }
        return VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 8) {
                Text("Stop \(index + 1) of \(g.stops.count)").font(.system(size: 12)).monospacedDigit().foregroundStyle(AU.muted(scheme))
                Spacer()
                stepButton("chevron.left", "Previous stop", disabled: index == 0) { step(g, -1) }
                stepButton("chevron.right", "Next stop", disabled: index == g.stops.count - 1) { step(g, 1) }
                HStack(spacing: 2) { KeyHint("J"); KeyHint("K") }.padding(.leading, 4)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(stop.title).font(.system(size: 18, weight: .semibold)).foregroundStyle(AU.fg(scheme))
                    .accessibilityAddTraits(.isHeader)
                if !stop.summary.trimmingCharacters(in: .whitespaces).isEmpty {
                    ForgeMarkdown(text: stop.summary).foregroundStyle(AU.muted(scheme))
                }
            }
            .frame(maxWidth: 960, alignment: .leading)
            if let a = stop.attention {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "eye").foregroundStyle(T3.hex(0xF59E0B))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(a.label).font(.system(size: 13, weight: .medium)).foregroundStyle(AU.fg(scheme))
                        ForgeMarkdown(text: a.note)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(T3.hex(0xF59E0B).opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(T3.hex(0xF59E0B).opacity(0.3), lineWidth: 1))
            }
            if !stop.excerpts.isEmpty {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(Array(stop.excerpts.enumerated()), id: \.offset) { _, e in
                        GuideExcerptView(excerpt: e, file: diff?.first { $0.path == e.path }, loading: diff == nil && diffError == nil,
                                         markers: stop.markers(for: e), onOpen: { onOpenFile(e.path) },
                                         onAskLines: onAsk.map { ask in { q in ask(stop, index, "\(e.path) lines \(e.start)-\(e.end): \(q)") } })
                    }
                }
            }
            if !stop.notes.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Notes on this stop").font(.system(size: 12, weight: .medium)).foregroundStyle(AU.muted(scheme))
                    ForEach(stop.letteredNotes, id: \.marker) { m in
                        HStack(alignment: .top, spacing: 10) {
                            NoteMarker(m.marker)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(m.note.title).font(.system(size: 13, weight: .medium)).foregroundStyle(AU.fg(scheme))
                                Text("\(m.note.path.split(separator: "/").last.map(String.init) ?? m.note.path):\(m.note.line)")
                                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(AU.muted(scheme))
                                ForgeMarkdown(text: m.note.body)
                            }
                        }
                    }
                }
            }
            if !others.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(stop.excerpts.isEmpty ? "Files in this stop" : "Also in this stop")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(AU.muted(scheme))
                    VStack(spacing: 0) {
                        ForEach(Array(others.enumerated()), id: \.offset) { i, f in
                            if i > 0 { Divider().overlay(AU.hairline(scheme)) }
                            Button { onOpenFile(f.path) } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "doc").font(.system(size: 11)).foregroundStyle(AU.muted(scheme))
                                    Text(f.path).font(.system(size: 12, design: .monospaced)).foregroundStyle(AU.fg(scheme)).lineLimit(1).truncationMode(.middle)
                                    if let n = f.note, !n.isEmpty {
                                        Text(n).font(.system(size: 12)).foregroundStyle(AU.muted(scheme)).lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                    if let df = diff?.first(where: { $0.path == f.path }) {
                                        Text("+\(df.added)").font(.system(size: 11)).foregroundStyle(T3.diffAdded)
                                        Text("-\(df.removed)").font(.system(size: 11)).foregroundStyle(T3.diffRemoved)
                                    }
                                }
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AU.hairline(scheme), lineWidth: 1))
                }
            }
            if !stop.questions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Questions to consider").font(.system(size: 12, weight: .medium)).foregroundStyle(AU.muted(scheme))
                    ForEach(stop.questions, id: \.self) { q in
                        if let onAsk {
                            // T3 GuideStop : une question se pose à l'agent d'un clic.
                            Button { onAsk(stop, index, q) } label: { ForgeMarkdown(text: q) }
                                .buttonStyle(.plain).help("Ask agent")
                        } else {
                            ForgeMarkdown(text: q)
                        }
                    }
                }
            }
            if let onAsk {
                Button { onAsk(stop, index, "") } label: {
                    Label("Ask about this stop", systemImage: "questionmark.bubble").font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain).foregroundStyle(AU.muted(scheme))
            }
            HStack {
                Spacer()
                if index < g.stops.count - 1 {
                    Button { step(g, 1) } label: {
                        HStack(spacing: 6) {
                            Text("Next: \(g.stops[index + 1].title)").font(.system(size: 13, weight: .medium))
                            Image(systemName: "arrow.right").font(.system(size: 12))
                        }
                        .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                        .padding(.horizontal, 12).frame(minHeight: 30)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(AU.fg(scheme)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Next: \(g.stops[index + 1].title)")
                } else if let onFinish {
                    Button { seen.insert(index); onFinish() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark").font(.system(size: 12))
                            Text("Finish review").font(.system(size: 13, weight: .medium))
                        }
                        .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                        .padding(.horizontal, 12).frame(minHeight: 30)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(AU.fg(scheme)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Finish review")
                }
            }
            .padding(.top, 16)
            .overlay(alignment: .top) { Rectangle().fill(AU.hairline(scheme)).frame(height: 1) }
        }
    }

    private func stepButton(_ icon: String, _ label: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 11, weight: .medium)).foregroundStyle(AU.fg(scheme))
                .frame(width: 24, height: 24).modifier(AUControlChrome())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .accessibilityLabel(label)
    }
}

/// One excerpt: caption, header (path, line range, open), the diff rows with note markers.
struct GuideExcerptView: View {
    @Environment(\.colorScheme) private var scheme
    let excerpt: ReviewGuideExcerpt
    let file: DiffFile?
    let loading: Bool
    let markers: [UInt32: [String]]
    let onOpen: () -> Void
    /// Au-delà, l'extrait est coupé (T3 `slice.shown` / `slice.total`).
    static let maxRows = 60
    /// T3 GuideExcerpt sans droit de commenter : la question part à l'agent (« Ask agent »).
    var onAskLines: ((String) -> Void)?
    @State private var asking = false
    @State private var question = ""

    var body: some View {
        let rows = excerpt.rows(in: file)
        VStack(alignment: .leading, spacing: 8) {
            if !excerpt.caption.trimmingCharacters(in: .whitespaces).isEmpty {
                ForgeMarkdown(text: excerpt.caption)
            }
            VStack(spacing: 0) {
                Button(action: onOpen) {
                    HStack(spacing: 8) {
                        Text(excerpt.path).font(.system(size: 12, design: .monospaced)).foregroundStyle(AU.muted(scheme))
                            .lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text("\(excerpt.start)–\(excerpt.end)").font(.system(size: 11)).monospacedDigit().foregroundStyle(AU.muted(scheme))
                        Image(systemName: "arrow.up.right").font(.system(size: 10)).foregroundStyle(AU.muted(scheme))
                    }
                    .padding(.horizontal, 12).frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(excerpt.path) at line \(excerpt.start) in full diff")
                Divider().overlay(AU.hairline(scheme))
                if rows.isEmpty && loading {
                    Text("Loading \(excerpt.path)...")
                        .font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                } else if rows.isEmpty {
                    // T3 GuideExcerpt : plage absente du diff chargé, avec « Open in Code ».
                    HStack(spacing: 8) {
                        Text("\(excerpt.path) lines \(excerpt.start)-\(excerpt.end) are not in the loaded diff.")
                            .font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                        Spacer(minLength: 4)
                        Button("Open in Code", action: onOpen).controlSize(.small)
                    }
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(spacing: 0) {
                        ForEach(rows.prefix(Self.maxRows)) { r in row(r) }
                        if rows.count > Self.maxRows {
                            // T3 : extrait tronqué, « showing N of M diff lines ».
                            Text(rows.count == 1 ? "showing \(Self.maxRows) of 1 diff line" : "showing \(Self.maxRows) of \(rows.count) diff lines")
                                .font(.system(size: 11)).foregroundStyle(AU.muted(scheme))
                                .padding(.horizontal, 12).padding(.vertical, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(AU.card(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AU.hairline(scheme), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            if let onAskLines {
                if asking {
                    HStack(spacing: 6) {
                        TextField("Ask the agent about these lines…", text: $question)
                            .textFieldStyle(.roundedBorder).font(.system(size: 12))
                            .onSubmit { send(onAskLines) }
                        Button("Cancel") { asking = false; question = "" }
                        Button("Ask agent") { send(onAskLines) }
                            .disabled(question.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .controlSize(.small)
                } else {
                    Button { asking = true } label: {
                        Label("Ask agent", systemImage: "questionmark.bubble").font(.system(size: 11.5))
                    }
                    .buttonStyle(.plain).foregroundStyle(AU.muted(scheme))
                }
            }
        }
    }

    private func send(_ ask: (String) -> Void) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        ask(q)
        question = ""
        asking = false
    }

    private func row(_ r: ReviewGuideExcerptRow) -> some View {
        let line = excerpt.side == "new" ? r.newLine : r.oldLine
        let marks = line.flatMap { markers[$0] } ?? []
        let tint: Color = r.kind == "add" ? T3.diffAdded : (r.kind == "del" ? T3.diffRemoved : .clear)
        return HStack(spacing: 0) {
            Text(r.oldLine.map(String.init) ?? "").frame(width: 36, alignment: .trailing)
            Text(r.newLine.map(String.init) ?? "").frame(width: 36, alignment: .trailing)
            Text(r.kind == "add" ? "+" : (r.kind == "del" ? "-" : " ")).frame(width: 18)
            Text(r.content).foregroundStyle(AU.fg(scheme)).lineLimit(1)
            Spacer(minLength: 8)
            ForEach(marks, id: \.self) { NoteMarker($0, small: true).padding(.trailing, 6) }
        }
        .font(.system(size: 12, design: .monospaced))
        .foregroundStyle(AU.muted(scheme))
        .frame(minHeight: 20)
        .background(tint.opacity(0.12))
    }
}

struct NoteMarker: View {
    @Environment(\.colorScheme) private var scheme
    let marker: String
    var small = false
    init(_ marker: String, small: Bool = false) { self.marker = marker; self.small = small }
    var body: some View {
        Text(marker).font(.system(size: small ? 10 : 11, weight: .semibold)).foregroundStyle(AU.fg(scheme))
            .frame(width: small ? 16 : 22, height: small ? 16 : 22)
            .background(RoundedRectangle(cornerRadius: small ? 4 : 6, style: .continuous).fill(AU.controlBg(scheme).opacity(4)))
            .overlay(RoundedRectangle(cornerRadius: small ? 4 : 6, style: .continuous).strokeBorder(AU.hairline(scheme), lineWidth: 1))
    }
}

struct KeyHint: View {
    @Environment(\.colorScheme) private var scheme
    let key: String
    init(_ key: String) { self.key = key }
    var body: some View {
        Text(key).font(.system(size: 10, weight: .medium)).foregroundStyle(AU.muted(scheme))
            .frame(minWidth: 16, minHeight: 16)
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(AU.hairline(scheme), lineWidth: 1))
            .accessibilityHidden(true)
    }
}

/// T3 "Technical details": a disclosure with the raw failure.
struct TechnicalDetails: View {
    @Environment(\.colorScheme) private var scheme
    let detail: String
    var alignLeading = false
    @State private var open = false
    var body: some View {
        VStack(alignment: alignLeading ? .leading : .center, spacing: 6) {
            Button { open.toggle() } label: {
                Text("Technical details").font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
            }
            .buttonStyle(.plain)
            if open {
                Text(detail).font(.system(size: 11, design: .monospaced)).foregroundStyle(AU.muted(scheme))
                    .textSelection(.enabled)
                    .padding(10).frame(maxWidth: 512, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(AU.controlBg(scheme).opacity(3)))
            }
        }
    }
}

/// J / K step through the tour while the tab is shown (T3 `aria-keyshortcuts="J K"`).
private struct KeyStepper: View {
    let onStep: (Int) -> Void
    var body: some View {
        ZStack {
            Button("") { onStep(1) }.keyboardShortcut("j", modifiers: [])
            Button("") { onStep(-1) }.keyboardShortcut("k", modifiers: [])
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
    }
}
