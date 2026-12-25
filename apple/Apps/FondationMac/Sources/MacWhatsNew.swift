import AppKit
import FondationKit
import SwiftUI

// "What's New" on the Mac: a window-modal sheet, shown by itself once per edition after an update
// (never on a fresh install), reopened from Help > What's New and Settings > About. Notes and rules
// live in FondationKit WhatsNew/ (release-notes.json, WhatsNewPolicy). Flag FONDATION_WHATS_NEW
// (environment or `-FONDATION_WHATS_NEW` argument): 1 shows it at every launch, 0 never by itself.
// E2E ids: fd.whatsnew.* (scripts/e2e-user/CONTRACT.md).

enum MacWhatsNew {
    /// Decided once, at the first read (the main window's first appearance, at launch).
    static let store = WhatsNewStore(hasPriorUsage: hasPriorUsage)

    /// The app was used before the notes existed: onboarding finished in a saved session. Only the
    /// persistent domain counts, not a launch argument (the E2E bench passes one).
    private static var hasPriorUsage: Bool {
        guard let id = Bundle.main.bundleIdentifier,
              let saved = UserDefaults.standard.persistentDomain(forName: id) else { return false }
        return saved["onboarding.completed"] != nil || saved["onboarding.inProgress"] != nil
    }
}

extension Notification.Name {
    /// Help > What's New and Settings > About: the main window shows the sheet of this version.
    static let fondationShowWhatsNew = Notification.Name("fondation.whatsNew.show")
}

/// Help > What's New.
struct WhatsNewCommand: Commands {
    var body: some Commands {
        CommandGroup(after: .help) {
            Button("What's New in Fondation") {
                NotificationCenter.default.post(name: .fondationShowWhatsNew, object: nil)
            }
            .disabled(MacWhatsNew.store.current == nil)
        }
    }
}

/// Settings > About row: "What's New in <version>".
struct WhatsNewAboutRow: View {
    var body: some View {
        if let current = MacWhatsNew.store.current {
            SRow("What's New in \(current.version)") {
                SButton("Open") { NotificationCenter.default.post(name: .fondationShowWhatsNew, object: nil) }
                    .accessibilityIdentifier("fd.whatsnew.reopen")
            }
        }
    }
}

/// Pictures of an edition, decoded before the sheet opens: a catalog picture not drawn in time, or
/// missing, left an empty area. A missing picture has no entry, and the sheet draws its symbol instead.
@MainActor
enum WhatsNewPictures {
    private(set) static var loaded: [String: CGImage] = [:]

    static func load(_ edition: ReleaseEdition) {
        let names = ([edition.highlight?.image] + edition.items.map(\.image)).compactMap { $0 }
        for name in names where loaded[name] == nil {
            loaded[name] = ImageRenderer(content: Image.releaseNote(name)).cgImage
        }
    }
}

private struct MacWhatsNewHost: ViewModifier {
    @State private var edition: ReleaseEdition?

    func body(content: Content) -> some View {
        content
            .sheet(item: $edition, onDismiss: { if let e = MacWhatsNew.store.current { MacWhatsNew.store.markSeen(e) } }) { e in
                MacWhatsNewSheet(edition: e) { edition = nil }
            }
            .task {
                guard let pending = MacWhatsNew.store.pending else { return }
                // After the window settles, never in the middle of the first paint.
                try? await Task.sleep(for: .milliseconds(1200))
                show(pending)
            }
            .onReceive(NotificationCenter.default.publisher(for: .fondationShowWhatsNew)) { _ in
                if let current = MacWhatsNew.store.current { show(current) }
            }
    }

    private func show(_ e: ReleaseEdition) {
        WhatsNewPictures.load(e)
        edition = e
    }
}

extension View {
    /// Release notes sheet of the main window (MacWhatsNew.swift).
    func macWhatsNew() -> some View { modifier(MacWhatsNewHost()) }
}

/// Layered surfaces: a base and raised cards, no glass on glass.
private enum MacWhatsNewTone {
    static func base(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x141415) : FStyle.hex(0xF5F5F7) }
    static func card(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x1C1C1E) : FStyle.hex(0xFFFFFF) }
    static func stroke(_ s: ColorScheme) -> Color { s == .dark ? .white.opacity(0.07) : .black.opacity(0.07) }
    static func indigo(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x8EA5FD) : FStyle.hex(0x4353D6) }
    static func onIndigo(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x0D1033) : .white }
    static func fg(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xF5F5F7) : FStyle.hex(0x1D1D1F) }
    static func muted(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xA1A1A6) : FStyle.hex(0x5E5E63) }
}

struct MacWhatsNewSheet: View {
    let edition: ReleaseEdition
    let onContinue: () -> Void
    /// Everything shown from the start (offscreen renders).
    var still = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// An inactive window greys the prominent button: its label goes back to the system colour.
    @Environment(\.controlActiveState) private var activeState
    @State private var shown = 0

    private var sections: [(kind: ReleaseNoteItem.Kind, items: [ReleaseNoteItem])] { edition.sections(for: .mac) }
    private var steps: Int { sections.count + 2 }

    var body: some View {
        VStack(spacing: 0) {
            if still {
                notes // ImageRenderer draws no ScrollView content
            } else {
                ScrollView { notes }.scrollBounceBehavior(.basedOnSize)
            }
            Divider().overlay(MacWhatsNewTone.stroke(scheme))
            HStack {
                if let date = edition.date {
                    Text(Self.displayDate(date)).textFont(12).foregroundStyle(MacWhatsNewTone.muted(scheme))
                }
                Spacer()
                Button(action: onContinue) {
                    Text("Continue").textFont(13, weight: .semibold).frame(minWidth: 96)
                        .foregroundStyle(activeState == .inactive ? AnyShapeStyle(.secondary) : AnyShapeStyle(MacWhatsNewTone.onIndigo(scheme)))
                }
                .buttonStyle(.borderedProminent)
                .tint(MacWhatsNewTone.indigo(scheme))
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("fd.whatsnew.continue")
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(MacWhatsNewTone.card(scheme))
        }
        .overlay(alignment: .topTrailing) { closeButton }
        .frame(width: 600)
        .frame(minHeight: still ? nil : 520, idealHeight: still ? nil : 700, maxHeight: still ? nil : 760)
        .background(MacWhatsNewTone.base(scheme))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.whatsnew.sheet")
        .accessibilityValue(edition.version)
        .task { await reveal() }
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 22) {
            header.macReveal(shown > 0, reduceMotion || still)
            if let h = edition.highlight { highlight(h).macReveal(shown > 1, reduceMotion || still) }
            ForEach(Array(sections.enumerated()), id: \.element.kind) { i, s in
                section(s.kind, s.items).macReveal(shown > i + 2, reduceMotion || still)
            }
        }
        .padding(.horizontal, 32)
        .padding(.top, 30)
        .padding(.bottom, 20)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Version \(edition.version)")
                .textFont(12, weight: .semibold)
                .foregroundStyle(MacWhatsNewTone.indigo(scheme))
            Text("What's New in Fondation")
                .textFont(30, weight: .semibold)
                .foregroundStyle(MacWhatsNewTone.fg(scheme))
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("fd.whatsnew.title")
            if let subtitle = edition.subtitle {
                Text(subtitle).textFont(14).foregroundStyle(MacWhatsNewTone.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.trailing, 40)
    }

    /// Picture on the left, words on the right: a wide sheet reads better side by side.
    /// No picture, the symbol on an indigo tile: the sheet always has something to look at.
    private func highlight(_ h: ReleaseHighlight) -> some View {
        HStack(spacing: 0) {
            Group {
                if let picture = h.image.flatMap({ WhatsNewPictures.loaded[$0] }) {
                    Image(decorative: picture, scale: 1).resizable().scaledToFill()
                } else {
                    ZStack {
                        MacWhatsNewTone.indigo(scheme)
                        Image(systemName: h.symbol).glyphFont(44, weight: .light)
                            .foregroundStyle(MacWhatsNewTone.onIndigo(scheme))
                    }
                }
            }
            .frame(width: 210, height: 150)
            .clipped()
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(h.title).textFont(19, weight: .semibold)
                    .foregroundStyle(MacWhatsNewTone.fg(scheme))
                Text(h.detail).textFont(13).foregroundStyle(MacWhatsNewTone.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(MacWhatsNewTone.card(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(MacWhatsNewTone.stroke(scheme), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("fd.whatsnew.highlight")
    }

    private func section(_ kind: ReleaseNoteItem.Kind, _ items: [ReleaseNoteItem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(kind.title, systemImage: kind.symbol)
                .textFont(12, weight: .semibold)
                .foregroundStyle(kind == .fixed ? MacWhatsNewTone.muted(scheme) : MacWhatsNewTone.indigo(scheme))
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("fd.whatsnew.section.\(kind.rawValue)")
                .padding(.leading, 2)
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                    if i > 0 { Divider().overlay(MacWhatsNewTone.stroke(scheme)).padding(.leading, 64) }
                    row(item)
                }
            }
            .background(MacWhatsNewTone.card(scheme))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(MacWhatsNewTone.stroke(scheme), lineWidth: 1))
        }
    }

    private func row(_ item: ReleaseNoteItem) -> some View {
        HStack(alignment: .top, spacing: 14) {
            tile(item)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).textFont(13, weight: .semibold).foregroundStyle(MacWhatsNewTone.fg(scheme))
                Text(item.detail).textFont(12.5).foregroundStyle(MacWhatsNewTone.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("fd.whatsnew.item")
    }

    /// Picture, else the symbol on a tile whose fill says the kind (solid, soft, neutral).
    private func tile(_ item: ReleaseNoteItem) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return Group {
            if let picture = item.image.flatMap({ WhatsNewPictures.loaded[$0] }) {
                Image(decorative: picture, scale: 1).resizable().scaledToFill()
            } else {
                ZStack {
                    switch item.kind {
                    case .new: shape.fill(MacWhatsNewTone.indigo(scheme))
                    case .improved: shape.fill(MacWhatsNewTone.indigo(scheme).opacity(0.15))
                    case .fixed: shape.fill(MacWhatsNewTone.fg(scheme).opacity(0.07))
                    }
                    Image(systemName: item.symbol).glyphFont(16, weight: .semibold)
                        .foregroundStyle(item.kind == .new ? MacWhatsNewTone.onIndigo(scheme)
                                         : item.kind == .improved ? MacWhatsNewTone.indigo(scheme) : MacWhatsNewTone.muted(scheme))
                }
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(shape)
        .overlay(shape.strokeBorder(MacWhatsNewTone.stroke(scheme), lineWidth: 0.5))
        .accessibilityHidden(true)
    }

    private var closeButton: some View {
        Button(action: onContinue) {
            Image(systemName: "xmark").glyphFont(11, weight: .bold)
                .foregroundStyle(MacWhatsNewTone.muted(scheme))
                .frame(width: 26, height: 26)
                .background(MacWhatsNewTone.fg(scheme).opacity(0.07), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .help("Close")
        .accessibilityLabel("Close")
        .accessibilityIdentifier("fd.whatsnew.close")
        .padding(16)
    }

    private func reveal() async {
        if reduceMotion || still { shown = steps; return }
        for step in 1...steps {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.88)) { shown = step }
            try? await Task.sleep(for: .milliseconds(70))
        }
    }

    private static func displayDate(_ raw: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        guard let d = f.date(from: raw) else { return raw }
        return d.formatted(date: .long, time: .omitted)
    }
}

private extension View {
    func macReveal(_ on: Bool, _ reduceMotion: Bool) -> some View {
        opacity(on || reduceMotion ? 1 : 0).offset(y: on || reduceMotion ? 0 : 10)
    }
}
