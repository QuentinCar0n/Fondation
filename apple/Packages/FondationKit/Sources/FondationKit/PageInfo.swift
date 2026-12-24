import SwiftUI

// The explanations of a page live behind one info button at the top right of the page, instead of
// a subtitle under every row and section. A row hands its explanation with `pageInfoNote`, a
// section with `pageInfoSection`; the page sets `pageInfoHosted` and shows `PageInfoButton`, which
// opens a sheet (iPhone, iPad) or a popover (Mac) with every note, section by section.
//
// What stays on the page: a label, a value, a state, an error, and what a person must know before
// a choice that cannot be undone or that sends data somewhere.

/// One explanation handed to the page: the row or section it belongs to and its full text.
public struct PageInfoNote: Equatable, Sendable, Identifiable {
    public let title: String
    public let text: String
    /// The section the row sits in; empty for a row outside a titled section.
    public var section: String
    public var id: String { [section, title, text].joined(separator: "\u{1F}") }

    public init(title: String, text: String, section: String = "") {
        self.title = title
        self.text = text
        self.section = section
    }
}

extension EnvironmentValues {
    /// True inside a page that shows `PageInfoButton`. Elsewhere (a sheet, a popover) nothing would
    /// show the notes, so rows and sections keep their explanation on screen. A sheet inherits the value
    /// of the view it is attached to: attach it outside the page's content, or set it back to false.
    @Entry public var pageInfoHosted: Bool = false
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

    /// The notes of a section: its own explanation first, then those of its rows, all marked with
    /// the section's title. A row of a nested section keeps the section it already has.
    static func section(_ title: String, _ text: String?, rows: [PageInfoNote]) -> [PageInfoNote] {
        var out: [PageInfoNote] = []
        if let text, !text.isEmpty { out.append(PageInfoNote(title: title, text: text, section: title)) }
        for note in rows {
            var n = note
            if n.section.isEmpty { n.section = title }
            out.append(n)
        }
        return out
    }

    /// The notes in page order, gathered under their section. Two sections with the same title
    /// that do not follow each other stay apart.
    static func groups(_ notes: [PageInfoNote]) -> [(section: String, notes: [PageInfoNote])] {
        var out: [(section: String, notes: [PageInfoNote])] = []
        for note in notes {
            if let last = out.indices.last, out[last].section == note.section {
                if !out[last].notes.contains(note) { out[last].notes.append(note) }
            } else {
                out.append((note.section, [note]))
            }
        }
        return out
    }
}

/// The notes of the page on screen, read only by its info button: a page that kept them as plain
/// `@State` would build every row again each time they change.
@MainActor @Observable
public final class PageInfoNotes {
    public private(set) var notes: [PageInfoNote] = []
    public init() {}
    public func set(_ new: [PageInfoNote]) { if new != notes { notes = new } }
}

extension View {
    /// Hands `text` to the page's info button, under the name of its row. Nil hands nothing.
    public func pageInfoNote(_ title: String, _ text: String?) -> some View {
        transformPreference(PageInfoNotesKey.self) { notes in
            if let text, !text.isEmpty { notes.append(PageInfoNote(title: title, text: text)) }
        }
    }

    /// Hands a section's explanation to the page's info button and gathers its rows' under it.
    public func pageInfoSection(_ title: String, _ text: String?) -> some View {
        transformPreference(PageInfoNotesKey.self) { notes in
            notes = PageInfo.section(title, text, rows: notes)
        }
    }
}

/// The explanation of a field or of a whole sheet. On a page with an info button, a long one keeps its
/// first sentence here (`PageInfo.split`) and goes whole behind the button; elsewhere all of it stays.
public struct PageNote: View {
    @Environment(\.pageInfoHosted) private var hosted
    let title: String
    let text: String

    /// `title`: what the text is about, shown above it behind the button. Without it, the text is about the page itself.
    public init(_ title: String, _ text: String) {
        self.title = title
        self.text = text
    }

    public init(_ text: String) { self.init("", text) }

    public var body: some View {
        let parts = hosted ? PageInfo.split(text) : (inline: text, more: nil)
        Group {
            if let inline = parts.inline {
                Text(inline).fixedSize(horizontal: false, vertical: true)
            } else {
                Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
        .pageInfoNote(title, parts.more)
    }
}

/// `pageInfoHost(_:inset:)`.
private struct PageInfoHostModifier: ViewModifier {
    let pageTitle: String
    let inset: CGFloat
    @State private var notes = PageInfoNotes()

    func body(content: Content) -> some View {
        content
            .pageInfoHost(notes)
            .overlay(alignment: .topTrailing) {
                PageInfoNotesButton(pageTitle: pageTitle, notes: notes).padding(inset)
            }
    }
}

extension View {
    /// Makes a sheet a page of its own: its explanations go behind an info button at its top right.
    public func pageInfoHost(_ pageTitle: String, inset: CGFloat = 16) -> some View {
        modifier(PageInfoHostModifier(pageTitle: pageTitle, inset: inset))
    }

    /// The same for a page that puts `PageInfoNotesButton` in its own header or toolbar.
    public func pageInfoHost(_ notes: PageInfoNotes) -> some View {
        environment(\.pageInfoHosted, true)
            .onPreferenceChange(PageInfoNotesKey.self) { [notes] new in notes.set(new) }
            // The notes are for this page only: the one behind it does not show them too.
            .transformPreference(PageInfoNotesKey.self) { $0 = [] }
    }
}

/// `PageInfoButton` for notes that live in a `PageInfoNotes`; nothing while the page has none.
public struct PageInfoNotesButton: View {
    let pageTitle: String
    let notes: PageInfoNotes

    public init(pageTitle: String, notes: PageInfoNotes) {
        self.pageTitle = pageTitle
        self.notes = notes
    }

    public var body: some View {
        if !notes.notes.isEmpty { PageInfoButton(pageTitle: pageTitle, notes: notes.notes) }
    }
}

#if os(iOS)
/// The page's info button in a navigation bar. The bar draws its own glass behind an item: off here,
/// the button has its circle already and the two made a double ring.
public struct PageInfoToolbarItem: ToolbarContent {
    let pageTitle: String
    let notes: PageInfoNotes

    public init(pageTitle: String, notes: PageInfoNotes) {
        self.pageTitle = pageTitle
        self.notes = notes
    }

    public var body: some ToolbarContent {
        if #available(iOS 26.0, *) { item.sharedBackgroundVisibility(.hidden) } else { item }
    }

    private var item: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) { PageInfoNotesButton(pageTitle: pageTitle, notes: notes) }
    }
}
#endif

/// The page's info button: a round circle of Liquid Glass with `info.circle`, 44 pt for a finger and
/// 28 pt for the Mac pointer. It opens a sheet on iPhone and iPad and a popover on the Mac with
/// every note of the page.
public struct PageInfoButton: View {
    let pageTitle: String
    let notes: [PageInfoNote]
    @State private var shown = false

    #if os(macOS)
    public static let diameter: CGFloat = 28
    private static let glyph: CGFloat = 15
    #else
    public static let diameter: CGFloat = 44
    private static let glyph: CGFloat = 17
    #endif

    public init(pageTitle: String, notes: [PageInfoNote]) {
        self.pageTitle = pageTitle
        self.notes = notes
    }

    public var body: some View {
        Button { shown = true } label: {
            Image(systemName: "info.circle")
                .glyphFont(Self.glyph)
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
                    Text(pageTitle).textFont(15, weight: .semibold)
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

/// Every note under the name of its row, gathered by section.
public struct PageInfoNotesList: View {
    let notes: [PageInfoNote]
    #if os(macOS)
    // The system text styles do not follow Settings > Appearance > Text size on the Mac.
    private let sizes: (section: CGFloat, title: CGFloat, text: CGFloat) = (13, 12, 12)
    #else
    private let sizes: (section: CGFloat, title: CGFloat, text: CGFloat) = (17, 15, 16)
    #endif

    public init(notes: [PageInfoNote]) { self.notes = notes }

    public var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            ForEach(Array(PageInfo.groups(notes).enumerated()), id: \.offset) { _, group in
                VStack(alignment: .leading, spacing: 12) {
                    if !group.section.isEmpty {
                        Text(group.section).textFont(sizes.section, weight: .semibold)
                            .accessibilityAddTraits(.isHeader)
                    }
                    ForEach(group.notes) { note in
                        VStack(alignment: .leading, spacing: 3) {
                            // The section's own explanation sits right under its name.
                            if !note.title.isEmpty, note.title != group.section {
                                Text(note.title).textFont(sizes.title, weight: .semibold)
                            }
                            // `.secondary` fell to 3.3:1 on the glass sheet; this stays above 4.5:1.
                            Text(note.text).textFont(sizes.text).foregroundStyle(.primary.opacity(0.8))
                                .lineSpacing(2)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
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
