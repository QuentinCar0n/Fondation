import SwiftUI
import Testing
@testable import FondationKit

/// Which parts of a request show above the composer, for the height there is (#28).
struct RequestPanelFitTests {
    /// A command to approve at the default text size, then at the largest one.
    private let small = RequestPanelFit.Parts(chrome: 56, body: 78, actions: 66, line: 40)
    private let large = RequestPanelFit.Parts(chrome: 110, body: 190, actions: 168, line: 78)
    private let plan = RequestPanelFit.Parts(chrome: 56, body: 900, actions: 66, line: 40)

    private func fit(_ parts: RequestPanelFit.Parts, room: CGFloat?, pill: CGFloat = 40, typing: Bool = false) -> RequestPanelFit {
        .of(parts, room: room, pill: pill, typing: typing)
    }

    @Test func aCardThatFitsShowsWithThePill() {
        #expect(fit(small, room: 400) == .init(folded: false, pinned: true, pill: true))
        #expect(fit(small, room: nil, typing: true) == .init(), "nothing limits it")
    }

    @Test func thePillLeavesBeforeTheRequestIsCut() {
        #expect(fit(small, room: 240).pill)
        #expect(fit(small, room: 239) == .init(folded: false, pinned: true, pill: false))
        #expect(fit(large, room: 391, pill: 95) == .init(folded: false, pinned: true, pill: false))
    }

    @Test func aLongPlanScrollsOverItsAnswersAndKeepsThePill() {
        #expect(fit(plan, room: 400) == .init(folded: false, pinned: true, pill: true))
    }

    /// The answers are never all that shows: with no room for one line of the request, they scroll with it.
    @Test(arguments: Array(stride(from: CGFloat(60), through: 700, by: 7))) func theAnswersNeverStandAlone(room: CGFloat) {
        for parts in [small, large, plan] where fit(parts, room: room).pinned {
            #expect(room - parts.chrome - parts.actions >= min(parts.body, parts.line))
        }
    }

    @Test func theKeyboardFoldsACardThatDoesNotFit() {
        #expect(fit(small, room: 155, typing: true) == .init(folded: true, pinned: true, pill: true))
        #expect(!fit(small, room: 155).folded, "a field of the card itself")
        #expect(!fit(small, room: 300, typing: true).folded, "a taller screen has the room")
        #expect(fit(large, room: 155, pill: 95, typing: true) == .init(folded: true, pinned: true, pill: false))
    }
}

@MainActor struct RequestCardPanelTests {
    @Test func aFoldedCardKeepsTheHeightsItHad() {
        let panel = RequestCardPanel()
        panel.setRoom(400)
        panel.setBody(200, line: 40, "a")
        panel.setActions(66, "a")
        panel.setCard(266, "a")
        panel.setWhole(322, "a")
        #expect(panel.parts("a") == .init(chrome: 56, body: 200, actions: 66, line: 40))
        panel.setTyping(true)
        panel.setRoom(155)
        #expect(panel.fit("a").folded)
        panel.setTyping(false)
        panel.setRoom(400)
        #expect(panel.fit("a") == .init())
        #expect(panel.parts("b") == .init(), "another request has its own")
    }

    /// Drawn for real: a long request in little height still has its answers at the bottom.
    @Test func theAnswersStayUnderWhatScrolls() async throws {
        #if os(macOS)
        let panel = RequestCardPanel(tallest: 200)
        let card = RequestCardStack(spacing: 10) { Color.red.frame(height: 900) } actions: { Color.blue.frame(height: 30) }
            .environment(\.requestCardPlace, RequestCardPlace(panel: panel, id: "a"))
            .frame(width: 300)
        let host = NSHostingView(rootView: card)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 300, height: 600), styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        for _ in 0..<40 where panel.parts("a").body != 900 || panel.parts("a").actions != 40 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(panel.parts("a").body == 900)
        #expect(panel.parts("a").actions == 40)
        #expect(panel.fit("a").pinned)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height <= 200 - 56 + 1, "never past the tallest, its margins included")
        #endif
    }

    /// A password card: its title names the item and the page, a `Site` line comes right under it. That
    /// start is whole on screen when the card opens, at any height, or the whole card scrolls from it.
    @Test func theItemAndTheSiteOpenOnScreen() async throws {
        let detail = SecretApprovalDetail("Values: password\nVault: Private\nSite: app.supabase.com\nAsked by: an agent in Soma")
        #expect(detail.site.map(\.value) == ["app.supabase.com"])
        #expect(detail.others.map(\.label) == ["Values", "Vault", "Asked by"])
        let panel = RequestCardPanel()
        panel.setBody(300, line: 40, "s")
        panel.setLead(120, "s")
        #expect(panel.parts("s").line == 120)
        panel.setRoom(56 + 120 + 66)
        #expect(panel.fit("s").pinned)
        panel.setRoom(56 + 119 + 66)
        #expect(!panel.fit("s").pinned, "the buttons scroll away before the title does")
        #if os(macOS)
        func lead(site: Bool) async throws -> CGFloat {
            let panel = RequestCardPanel(tallest: 200)
            let host = NSHostingView(rootView: ApprovalCard(subject: .command, requestId: "secapr_1",
                message: "OnePass: Fondation would like to use \"Supabase (Soma)\" for a page in the browser",
                command: "Values: password\nVault: Private" + (site ? "\nSite: app.supabase.com" : ""), disabled: false) { _ in }
                .environment(\.requestCardPlace, RequestCardPlace(panel: panel, id: "s")).frame(width: 300))
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 300, height: 400), styleMask: [], backing: .buffered, defer: true)
            window.contentView = host
            for _ in 0..<40 where panel.parts("s").line == 40 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            return panel.parts("s").line
        }
        let title = try await lead(site: false), both = try await lead(site: true)
        #expect(title > 40, "the title is measured")
        #expect(both > title + 12, "and the site under it")
        #endif
    }

    @Test func aQuestionAnsweredByATapScrollsWhole() throws {
        func item(_ kind: String) throws -> TurnItem {
            try MainChatDecodingTests.item(#"{"id":"i","thread_id":"a","run_id":"r","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":\#(kind)}"#)
        }
        #expect(ChildRequestsCard.scrollsWhole(try item(#"{"type":"user_input_request","request_id":"q","prompt":"Which?","options":["a","b"]}"#)))
        #expect(!ChildRequestsCard.scrollsWhole(try item(#"{"type":"approval_request","request_id":"p","title":"Run a command","command":"git push"}"#)))
    }

    /// The composer floats over the chat, with a space above it: a row that scrolls there is not seen while a request
    /// waits, for the card of the sub-agents and for the one of the main chat.
    @MainActor @Test(arguments: [ColorScheme.light, .dark]) func noRowShowsUnderACard(_ scheme: ColorScheme) throws {
        #if os(macOS)
        let page = ZStack(alignment: .bottom) {
            Color.red
            VStack(spacing: 0) {
                Color.clear.frame(height: 60).modifier(ChildRequestsSurface(floats: true)).padding(.bottom, 8)
                Color.clear.frame(height: 80) // the composer and its margins
            }
            .padding(.horizontal, 14)
        }
        .frame(width: 200, height: 240)
        .environment(\.colorScheme, scheme)
        let image = try #require(ImageRenderer(content: page).cgImage)
        let bitmap = NSBitmapImageRep(cgImage: image)
        func row(_ x: Int, _ y: Int) throws -> Bool {
            let c = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            return c.redComponent > 0.8 && c.greenComponent < 0.4
        }
        #expect(try row(100, 40), "the chat shows above the card")
        #expect(try !row(100, 120), "not in the card")
        #expect(try !row(100, 156), "not between the card and the composer")
        #expect(try !row(4, 156), "nor in the margin beside them")
        #expect(try !row(100, 236), "nor under the composer")
        #endif
    }
}
