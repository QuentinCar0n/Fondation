import SwiftUI

// A request card in a panel above the composer (#28, and the sub-agents' card of #12). Its answers stay
// at the bottom of the panel and only what is above them scrolls. RequestPanelFit says which parts show
// in the height there is.

/// Which parts of a request show.
struct RequestPanelFit: Equatable {
    /// Only the line with the name of the chat.
    var folded = false
    /// The answers stay in view under what scrolls. When there is no room for them and one line of the
    /// request, the whole card scrolls from its start.
    var pinned = true
    /// How many chats need the person, under the card.
    var pill = true

    /// Natural heights of the parts of a card.
    struct Parts: Equatable {
        /// What stands around the card: the name of the chat, the margins.
        var chrome: CGFloat = 56
        /// What scrolls.
        var body: CGFloat = 90
        /// The answers.
        var actions: CGFloat = 66
        /// One whole line of the request, and the start of the next one.
        var line: CGFloat = 40
    }

    /// Height of the request that makes it readable: a short one is whole, a long one scrolls from there.
    static let readable: CGFloat = 96

    /// - room: from the top bar to the composer; nil when nothing limits it.
    /// - pill: height of the pill with the space above it.
    /// - typing: the keyboard is up for a field outside the panel.
    static func of(_ parts: Parts, room: CGFloat?, pill: CGFloat, typing: Bool) -> Self {
        guard let room else { return .init() }
        let read = parts.chrome + min(parts.body, max(parts.line, readable)) + parts.actions
        if typing, read > room { return .init(folded: true, pinned: true, pill: parts.chrome + pill <= room) }
        return .init(folded: false, pinned: parts.chrome + min(parts.body, parts.line) + parts.actions <= room, pill: read + pill <= room)
    }
}

/// The panel's side of the cards it holds: the room there is, and the heights they had when open.
@MainActor @Observable
final class RequestCardPanel {
    private struct Measured { var parts = RequestPanelFit.Parts(); var card: CGFloat?; var whole: CGFloat?; var line: CGFloat = 40; var lead: CGFloat = 0 }
    private var measured: [String: Measured] = [:]
    private(set) var room: CGFloat?
    private(set) var pill: CGFloat = 40
    private(set) var typing = false
    /// The panel never grows past this.
    var tallest: CGFloat

    init(tallest: CGFloat = .infinity) { self.tallest = tallest }

    private var limit: CGFloat? { min(room ?? .infinity, tallest) == .infinity ? nil : min(room ?? .infinity, tallest) }

    func parts(_ id: String) -> RequestPanelFit.Parts { measured[id]?.parts ?? .init() }
    func fit(_ id: String) -> RequestPanelFit { .of(parts(id), room: limit, pill: pill, typing: typing) }
    /// The most the card may take, its answers included.
    func most(_ id: String) -> CGFloat { max(1, tallest - parts(id).chrome) }

    func setBody(_ height: CGFloat, line: CGFloat, _ id: String) { change(id) { $0.parts.body = height; $0.line = line } }
    /// What must be on screen when the card opens, in place of one line.
    func setLead(_ height: CGFloat, _ id: String) { change(id) { $0.lead = height } }
    func setActions(_ height: CGFloat, _ id: String) { change(id) { $0.parts.actions = height } }
    func setCard(_ height: CGFloat, _ id: String) { change(id) { $0.card = height } }
    /// The open panel. A folded one says nothing of its card.
    func setWhole(_ height: CGFloat, _ id: String) { change(id) { $0.whole = height } }
    func setPill(_ height: CGFloat) { if abs(pill - height) > 0.5 { pill = height } }
    func setRoom(_ height: CGFloat) { if abs((room ?? 0) - height) > 0.5 { room = height } }
    func setTyping(_ value: Bool) { if typing != value { typing = value } }

    private func change(_ id: String, _ edit: (inout Measured) -> Void) {
        var m = measured[id] ?? Measured()
        let old = m.parts
        edit(&m)
        m.parts.line = max(m.line, m.lead)
        if let card = m.card, let whole = m.whole, whole >= card { m.parts.chrome = whole - card }
        if m.parts != old || measured[id]?.card != m.card || measured[id]?.whole != m.whole || measured[id]?.line != m.line || measured[id]?.lead != m.lead { measured[id] = m }
    }
}

struct RequestCardPlace {
    let panel: RequestCardPanel
    let id: String
}

extension EnvironmentValues {
    /// Set by a panel above the composer. Nil in the conversation, where a card is as tall as it needs.
    @Entry var requestCardPlace: RequestCardPlace?
}

private struct RequestCardLead: ViewModifier {
    @Environment(\.requestCardPlace) private var place
    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [place] in place?.panel.setLead($0 + FBottomFade.height, place?.id ?? "") }
    }
}

extension View {
    /// The start of a card that is whole on screen when it opens on a panel.
    func requestCardLead() -> some View { modifier(RequestCardLead()) }
}

/// The content of a request card, then its answers. In the conversation, a plain stack.
struct RequestCardStack<Content: View, Actions: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions
    @Environment(\.requestCardPlace) private var place
    @ScaledMetric(relativeTo: .footnote) private var line: CGFloat = 16
    @State private var more = false

    var body: some View {
        if let place { inPanel(place) } else {
            VStack(alignment: .leading, spacing: spacing) {
                content
                actions
            }
        }
    }

    private func inPanel(_ place: RequestCardPlace) -> some View {
        let panel = place.panel, id = place.id
        let parts = panel.parts(id)
        let pinned = panel.fit(id).pinned
        let least = min(parts.body, parts.line)
        let most = pinned ? min(parts.body, max(least, panel.most(id) - parts.actions)) : min(parts.body + parts.actions, panel.most(id))
        return VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: spacing) { content }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        // The margins of the command box, one line, and the fade over the next one.
                        .onGeometryChange(for: [CGFloat].self) { [line] in [$0.size.height, 10 + line + FBottomFade.height] } action: { panel.setBody($0[0], line: $0[1], id) }
                    if !pinned { footer(panel, id) }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height - $0.visibleRect.maxY > 4 } action: { _, now in more = now }
            // Cut words fade out: the request goes on below.
            .fBottomFade(more)
            .frame(minHeight: max(1, least), maxHeight: max(1, most))
            if pinned { footer(panel, id) }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panel.setCard($0, id) }
    }

    private func footer(_ panel: RequestCardPanel, _ id: String) -> some View {
        VStack(alignment: .leading, spacing: spacing) { actions }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, spacing)
            // The buttons stop growing here: the text of the request keeps growing, and needs their height.
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panel.setActions($0, id) }
    }
}

#if os(iOS)
import UIKit

extension View {
    /// Behind the panel, with its frame: tells it the room above the composer, and when the keyboard is
    /// up for a field that is not in it.
    func measuresRequestRoom(_ panel: RequestCardPanel) -> some View {
        background {
            GeometryReader { proxy in
                // The place of the bottom edge: the view is asked again each time it moves.
                RequestRoomAnchor(panel: panel, bottom: proxy.frame(in: .global).maxY)
            }
            .accessibilityHidden(true)
        }
    }
}

private struct RequestRoomAnchor: UIViewRepresentable {
    let panel: RequestCardPanel
    let bottom: CGFloat
    func makeUIView(context: Context) -> RequestRoomView { RequestRoomView(panel) }
    func updateUIView(_ view: RequestRoomView, context: Context) {
        view.panel = panel
        view.tell()
    }
}

final class RequestRoomView: UIView {
    var panel: RequestCardPanel
    private var keyboard = KeyboardWatch.shared.visible
    private var writesHere = false

    init(_ panel: RequestCardPanel) {
        self.panel = panel
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        let center = NotificationCenter.default
        for name in [UITextField.textDidBeginEditingNotification, UITextView.textDidBeginEditingNotification] {
            center.addObserver(self, selector: #selector(began), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(shown), name: UIResponder.keyboardWillShowNotification, object: nil)
        center.addObserver(self, selector: #selector(hidden), name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        tell()
        // The page has its top bar once it is open.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            self?.tell()
        }
    }
    override func layoutSubviews() { super.layoutSubviews(); tell() }

    /// Whether `field` is drawn over this view.
    func holds(_ field: UIView) -> Bool {
        window != nil && field.window === window && bounds.contains(field.convert(CGPoint(x: field.bounds.midX, y: field.bounds.midY), to: self))
    }

    @objc private func began(_ note: Notification) {
        guard let field = note.object as? UIView else { return }
        writesHere = holds(field)
        tell()
    }
    @objc private func shown() { keyboard = true; tell() }
    @objc private func hidden() { keyboard = false; tell() }

    /// After the layout in progress: the panel draws from these values.
    func tell() {
        Task { @MainActor [weak self] in
            guard let self, self.window != nil, let page = self.page else { return }
            self.panel.setTyping(self.keyboard && !self.writesHere)
            // In the page's own coordinates: the zoom that opens it changes nothing here.
            let room = self.convert(CGPoint(x: 0, y: self.bounds.maxY), to: page).y - page.safeAreaInsets.top
            if room > 0 { self.panel.setRoom(room) }
        }
    }

    private var page: UIView? {
        var r: UIResponder? = next
        while let current = r {
            if let c = current as? UIViewController { return c.viewIfLoaded }
            r = current.next
        }
        return nil
    }
}

enum KeyboardAway {
    @MainActor static func now() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
#endif
