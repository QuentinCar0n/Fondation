import SwiftUI

// Long explanations of a page live behind one info button at the top right of the page, instead
// of paragraphs under every section. A section keeps its first sentence when it is short (the
// essential hint) and hands the rest to the page with `pageInfoNote`; the page shows
// `PageInfoButton`, which opens a sheet (iPhone, iPad) or a popover (Mac) with every note.

/// One explanation handed to the page: the section it belongs to and its full text.
public struct PageInfoNote: Equatable, Sendable, Identifiable {
    public let title: String
    public let text: String
    public var id: String { title + "\u{1F}" + text }

    public init(title: String, text: String) {
        self.title = title
        self.text = text
    }
}

/// The notes of the sections on screen, in page order.
public struct PageInfoNotesKey: PreferenceKey {
    public static let defaultValue: [PageInfoNote] = []
    public static func reduce(value: inout [PageInfoNote], nextValue: () -> [PageInfoNote]) {
        value.append(contentsOf: nextValue())
    }
}

public enum PageInfo {
    /// Longest text kept under a section as it is, in characters: about two lines of footnote on an
    /// iPhone, one line under a Mac settings group.
    public static let inlineLimit = 90

    /// What stays under the section and what moves behind the page's info button. A short text
    /// stays whole. A long one keeps its first sentence when that sentence is short, and the full
    /// text goes to the info button, so nothing is lost.
    public static func split(_ text: String, limit: Int = inlineLimit) -> (inline: String?, more: String?) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > limit else { return (t.isEmpty ? nil : t, nil) }
        if let end = firstSentenceEnd(t) {
            let first = String(t[..<end]).trimmingCharacters(in: .whitespaces)
            if first.count <= limit, first.count < t.count { return (first, t) }
        }
        return (nil, t)
    }

    /// End of the first sentence: a period, question or exclamation mark followed by a space.
    private static func firstSentenceEnd(_ t: String) -> String.Index? {
        var i = t.startIndex
        while i < t.endIndex {
            let next = t.index(after: i)
            if ".?!".contains(t[i]), next < t.endIndex, t[next] == " " { return next }
            i = next
        }
        return nil
    }
}

extension View {
    /// Hands `text` to the page's info button, under the section `title`. Nil hands nothing.
    public func pageInfoNote(_ title: String, _ text: String?) -> some View {
        transformPreference(PageInfoNotesKey.self) { notes in
            if let text, !text.isEmpty { notes.append(PageInfoNote(title: title, text: text)) }
        }
    }
}

/// The page's info button: a round 44 pt circle of Liquid Glass with `info.circle`. It opens a
/// sheet on iPhone and iPad and a popover on the Mac with every note of the page.
public struct PageInfoButton: View {
    let pageTitle: String
    let notes: [PageInfoNote]
    @State private var shown = false

    public static let diameter: CGFloat = 44

    public init(pageTitle: String, notes: [PageInfoNote]) {
        self.pageTitle = pageTitle
        self.notes = notes
    }

    public var body: some View {
        Button { shown = true } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: Self.diameter, height: Self.diameter)
                .modifier(PageInfoGlass())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("About this page")
        .accessibilityHint("Shows the explanations of this page")
        .accessibilityIdentifier("fd.page.info")
        .help("About this page")
        #if os(iOS)
        .sheet(isPresented: $shown) {
            NavigationStack {
                ScrollView { PageInfoNotesList(notes: notes).padding(20) }
                    .navigationTitle(pageTitle)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { shown = false } }
                    }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        #else
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(pageTitle).font(.system(size: 15, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    PageInfoNotesList(notes: notes)
                }
                .padding(18)
            }
            .frame(width: 360)
            .frame(maxHeight: 460)
        }
        #endif
    }
}

/// Every note, each under the name of its section.
struct PageInfoNotesList: View {
    let notes: [PageInfoNote]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(notes) { note in
                VStack(alignment: .leading, spacing: 4) {
                    if !note.title.isEmpty {
                        Text(note.title).font(.subheadline.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                    }
                    Text(note.text).font(.callout).foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Interactive Liquid Glass circle (iOS 26, macOS 26), a material before.
private struct PageInfoGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content.background(.regularMaterial, in: Circle())
        }
    }
}
