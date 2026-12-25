#if os(macOS)
import AppKit
#endif
@testable import FondationKit
import SwiftUI
import Testing

/// When the conversation moves with the composer, and when it is put in place at once (#25).
@Suite struct ComposerInsetTests {
    private func inset(_ height: CGFloat, files: Int, draft: String? = "A") -> ComposerInset {
        ComposerInset(height: height, draft: draft, files: files)
    }

    @Test func aFileThatComesOrGoesMovesTheConversation() {
        #expect(inset(212, files: 1).motion(after: inset(132, files: 0), reduceMotion: false) == FMotion.spring)
        #expect(inset(132, files: 0).motion(after: inset(212, files: 3), reduceMotion: false) == FMotion.spring)
    }

    @Test func aTypedLineIsPutInPlaceAtOnce() {
        #expect(inset(152, files: 0).motion(after: inset(132, files: 0), reduceMotion: false) == nil)
        #expect(inset(232, files: 1).motion(after: inset(212, files: 1), reduceMotion: false) == nil)
    }

    @Test func anotherChatIsPutInPlaceAtOnce() {
        #expect(inset(212, files: 1, draft: "B").motion(after: inset(132, files: 0), reduceMotion: false) == nil)
        #expect(inset(132, files: 0).motion(after: inset(212, files: 1, draft: nil), reduceMotion: false) == nil)
    }

    @Test func reduceMotionMovesNothing() {
        #expect(inset(212, files: 1).motion(after: inset(132, files: 0), reduceMotion: true) == nil)
    }
}

#if os(macOS)
/// Reduce Motion: the composer has its new height in the first frame. It used to travel, and on its way it left the window.
@MainActor @Suite(.serialized) struct ComposerInsetPlaceTests {
    final class Files: ObservableObject { @Published var count = 0 }
    struct Probe: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }
    struct Screen: View {
        @ObservedObject var files: Files
        let probe: NSView
        @State private var inset: CGFloat = 0
        var body: some View {
            VStack(spacing: 0) {
                if files.count > 0 { Color.red.frame(height: 80).transition(.opacity) }
                Color.green.frame(height: 40)
            }
            .background(Probe(view: probe))
            .composerInset($inset, draft: "A", files: { files.count })
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }

    /// The heights of the composer while a file comes, one per frame of 60 per second: until it has its new height, then for
    /// thirty more. A loaded Mac can take seconds to lay the window out, so both waits have a long limit.
    private func heights(reduceMotion: Bool) async throws -> [CGFloat] {
        let files = Files(), probe = NSView()
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 300, height: 300), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Screen(files: files, probe: probe).environment(\._accessibilityReduceMotion, reduceMotion))
        window.orderBack(nil)
        defer { window.close() }
        let limit = ContinuousClock.now + .seconds(30)
        while probe.bounds.height != 40, .now < limit { try await Task.sleep(for: .milliseconds(16)) }
        try #require(probe.bounds.height == 40, "the window was never laid out")
        withAnimation(.linear(duration: 1.5)) { files.count = 1 }
        var seen: [CGFloat] = [], after = 0
        while after < 30, .now < limit {
            try await Task.sleep(for: .milliseconds(16))
            seen.append(probe.bounds.height)
            if after > 0 || seen.last == 120 { after += 1 }
        }
        #expect(after == 30, "the new height never came")
        return seen
    }

    @Test func reduceMotionPutsTheComposerInPlaceAtOnce() async throws {
        let seen = try await heights(reduceMotion: true)
        #expect(seen.last == 120)
        #expect(seen.allSatisfy { $0 == 40 || $0 == 120 }, "\(seen)")
    }

    @Test func withoutReduceMotionItGrows() async throws {
        let seen = try await heights(reduceMotion: false)
        #expect(seen.last == 120)
        #expect(seen.contains { $0 > 41 && $0 < 119 }, "\(seen)")
    }
}
#endif
