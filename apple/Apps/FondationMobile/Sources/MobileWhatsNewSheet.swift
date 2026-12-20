import FondationKit
import SwiftUI

// "What's New" sheet on iPhone and iPad: version eyebrow, serif title, a hero card for the
// edition's highlight, then New / Improved / Fixed sections, one Continue pinned at the bottom and
// a round Liquid Glass close button. Content comes from FondationKit's release notes
// (release-notes.json). Parts come in one after the other (all at once with Reduce Motion).
// E2E ids: fd.whatsnew.* (scripts/e2e-user/CONTRACT.md).

/// Colours of the sheet: the indigo accent of the design system, fixed whatever the app theme, so
/// the notes look the same for everyone.
enum WhatsNewTone {
    static let indigo = MobileDynamicColor.color(light: 0x4353D6, dark: 0x8EA5FD)
    /// Glyph on an indigo tile.
    static let onIndigo = MobileDynamicColor.color(light: 0xFFFFFF, dark: 0x0D1033)
    static let indigoSoft = MobileDynamicColor.color(light: 0x4353D6, dark: 0x8EA5FD, alpha: 0.14)
}

struct MobileWhatsNewSheet: View {
    let edition: ReleaseEdition
    /// Opens a deep link of an item (`bots`...). The sheet closes first.
    var onLink: (String) -> Void = { _ in }
    let onContinue: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var shown = 0

    private var sections: [(kind: ReleaseNoteItem.Kind, items: [ReleaseNoteItem])] { edition.sections(for: .ios) }
    /// Header, highlight, each section, then the button.
    private var steps: Int { sections.count + 3 }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header.reveal(shown > 0, reduceMotion)
                if let h = edition.highlight {
                    MobileWhatsNewHighlight(highlight: h, compact: typeSize.isAccessibilitySize) { open(h.link) }
                        .reveal(shown > 1, reduceMotion)
                }
                ForEach(Array(sections.enumerated()), id: \.element.kind) { i, section in
                    MobileWhatsNewSection(kind: section.kind, items: section.items, onLink: open)
                        .reveal(shown > i + 2, reduceMotion)
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 30)
            .padding(.bottom, 16)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) { continueBar }
        .overlay(alignment: .topTrailing) { closeButton }
        .background(MStyle.screen.ignoresSafeArea())
        .presentationDetents([.large])
        .presentationCornerRadius(38)
        .presentationBackground(MStyle.screen)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.whatsnew.sheet")
        .accessibilityValue(edition.version)
        .task { await reveal() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Version \(edition.version)".uppercased())
                .font(.caption.weight(.semibold))
                .tracking(1.2)
                .foregroundStyle(WhatsNewTone.indigo)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            Text("What's New")
                .font(.system(.largeTitle, design: .serif, weight: .semibold))
                .foregroundStyle(MStyle.fg)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("fd.whatsnew.title")
            if let subtitle = edition.subtitle {
                Text(subtitle)
                    .font(.body)
                    .foregroundStyle(MStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.trailing, 44) // clear of the close button
        .accessibilityElement(children: .combine)
    }

    private var continueBar: some View {
        Button(action: onContinue) {
            Text("Continue")
                .font(.headline)
                .foregroundStyle(WhatsNewTone.onIndigo)
                .frame(maxWidth: .infinity, minHeight: 34)
        }
        .whatsNewProminent()
        .controlSize(.large)
        .accessibilityIdentifier("fd.whatsnew.continue")
        .frame(maxWidth: 620)
        .padding(.horizontal, 22)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
        .background {
            // Content scrolls under a soft fade instead of a hard edge.
            LinearGradient(colors: [MStyle.screen.opacity(0), MStyle.screen.opacity(0.92), MStyle.screen],
                           startPoint: .top, endPoint: .init(x: 0.5, y: 0.45))
                .ignoresSafeArea()
        }
        .opacity(shown >= steps || reduceMotion ? 1 : 0)
    }

    private var closeButton: some View {
        Button(action: onContinue) {
            Image(systemName: "xmark")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(MStyle.fg)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .whatsNewGlassCircle()
        .padding(.top, 16)
        .padding(.trailing, 16)
        .accessibilityLabel("Close")
        .accessibilityIdentifier("fd.whatsnew.close")
        .accessibilitySortPriority(-1)
    }

    private func open(_ link: String?) {
        guard let link else { return }
        onContinue()
        onLink(link)
    }

    private func reveal() async {
        if reduceMotion { shown = steps; return }
        try? await Task.sleep(for: .milliseconds(80))
        for step in 1...steps {
            withAnimation(.spring(response: 0.55, dampingFraction: 0.86)) { shown = step }
            try? await Task.sleep(for: .milliseconds(step == 1 ? 140 : 90))
        }
    }
}

/// The edition's highlight: a dark picture card (the art is dark in both schemes) with its title
/// and one sentence over a gradient. At accessibility text sizes the picture shrinks and the text
/// moves under it, so nothing is clipped.
struct MobileWhatsNewHighlight: View {
    let highlight: ReleaseHighlight
    let compact: Bool
    let onOpen: () -> Void
    @ScaledMetric(relativeTo: .title2) private var pictureHeight: CGFloat = 210

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The art band, fading into the card, then the words below it: never text over the art.
            picture
                .frame(height: compact ? 120 : min(max(pictureHeight, 180), 240))
                .frame(maxWidth: .infinity)
                .clipped()
                .overlay(alignment: .bottom) {
                    LinearGradient(colors: [Self.ink.opacity(0), Self.ink], startPoint: .top, endPoint: .bottom)
                        .frame(height: 70)
                }
            text(onDark: true)
                .padding(.horizontal, 20)
                .padding(.top, 2)
                .padding(.bottom, 20)
        }
        .background(Self.ink)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(MStyle.overlay.opacity(0.08), lineWidth: 0.5))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("fd.whatsnew.highlight")
        .modifier(OptionalLink(enabled: highlight.link != nil, label: "Open", action: onOpen))
    }

    /// Card colour: the near-black of the art, in both schemes.
    private static let ink = Color(red: 0.043, green: 0.047, blue: 0.051)

    @ViewBuilder private var picture: some View {
        if let image = highlight.image {
            Image.releaseNote(image).resizable().scaledToFill()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .scaleEffect(1.25) // the orb fills the band
                .accessibilityHidden(true)
        } else {
            ZStack {
                WhatsNewTone.indigo
                Image(systemName: highlight.symbol).font(.system(size: 64, weight: .light)).foregroundStyle(.white)
            }
            .accessibilityHidden(true)
        }
    }

    private func text(onDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(highlight.title)
                .font(.system(.title2, design: .serif, weight: .semibold))
                .foregroundStyle(onDark ? .white : MStyle.fg)
            Text(highlight.detail)
                .font(.subheadline)
                .foregroundStyle(onDark ? .white.opacity(0.82) : MStyle.muted)
                .fixedSize(horizontal: false, vertical: true)
            if highlight.link != nil {
                Button(action: onOpen) {
                    HStack(spacing: 4) {
                        Text("Take a look")
                        Image(systemName: "chevron.right").font(.caption.weight(.bold))
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(onDark ? .white : WhatsNewTone.indigo)
                    .padding(.top, 6)
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true) // the card itself carries the action
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One section (New, Improved, Fixed): a small tinted header, then its rows in a card.
struct MobileWhatsNewSection: View {
    let kind: ReleaseNoteItem.Kind
    let items: [ReleaseNoteItem]
    let onLink: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(kind.title, systemImage: kind.symbol)
                .font(.footnote.weight(.semibold))
                .textCase(.uppercase)
                .tracking(0.8)
                .foregroundStyle(kind == .fixed ? MStyle.muted : WhatsNewTone.indigo)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("fd.whatsnew.section.\(kind.rawValue)")
                .padding(.leading, 4)
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                    if i > 0 { Divider().overlay(MStyle.borderSubtle).padding(.leading, 76) }
                    MobileWhatsNewRow(item: item) { onLink(item.link) }
                }
            }
            .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
    }
}

struct MobileWhatsNewRow: View {
    let item: ReleaseNoteItem
    let onOpen: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .headline) private var tile: CGFloat = 44

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
        layout {
            icon
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.headline).foregroundStyle(MStyle.fg)
                Text(item.detail).font(.subheadline).foregroundStyle(MStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if item.link != nil {
                    Button(action: onOpen) {
                        HStack(spacing: 3) {
                            Text("Show me")
                            Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(WhatsNewTone.indigo)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                    .accessibilityHidden(true) // the row carries the action
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("fd.whatsnew.item")
        .modifier(OptionalLink(enabled: item.link != nil, label: "Show me", action: onOpen))
    }

    /// Picture when the item has one, else its symbol on a tile whose fill says the kind:
    /// solid indigo for New, soft indigo for Improved, neutral for Fixed.
    @ViewBuilder private var icon: some View {
        let size = min(max(tile, 44), 64)
        let shape = RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
        Group {
            if let image = item.image {
                Image.releaseNote(image).resizable().scaledToFill()
            } else {
                ZStack {
                    switch item.kind {
                    case .new: shape.fill(WhatsNewTone.indigo)
                    case .improved: shape.fill(WhatsNewTone.indigoSoft)
                    case .fixed: shape.fill(MStyle.overlay.opacity(0.07))
                    }
                    Image(systemName: item.symbol)
                        .font(.system(size: size * 0.45, weight: .semibold))
                        .foregroundStyle(item.kind == .new ? WhatsNewTone.onIndigo : item.kind == .improved ? WhatsNewTone.indigo : MStyle.muted)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(shape.strokeBorder(MStyle.overlay.opacity(0.08), lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

/// A VoiceOver action on a combined element, only when it has a link.
private struct OptionalLink: ViewModifier {
    let enabled: Bool
    let label: String
    let action: () -> Void
    func body(content: Content) -> some View {
        if enabled {
            content.accessibilityAction(named: Text(label), action)
        } else {
            content
        }
    }
}

private extension View {
    /// Fade and rise in; immediate with Reduce Motion.
    func reveal(_ on: Bool, _ reduceMotion: Bool) -> some View {
        opacity(on || reduceMotion ? 1 : 0)
            .offset(y: on || reduceMotion ? 0 : 16)
    }

    @ViewBuilder func whatsNewProminent() -> some View {
        if #available(iOS 26.0, *) {
            buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(WhatsNewTone.indigo)
        } else {
            buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(WhatsNewTone.indigo)
        }
    }

    @ViewBuilder func whatsNewGlassCircle() -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular.interactive(), in: Circle())
        } else {
            background(.regularMaterial, in: Circle())
        }
    }
}
