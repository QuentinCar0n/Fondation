#if os(macOS)
import AppKit
@testable import FondationKit
import SwiftUI
import Testing

/// Reduce Motion: a file that goes leaves its place at once, and what stands beside and under it is in place in the same frame (#25).
@MainActor @Suite(.serialized) struct ComposerFilesMotionTests {
    final class Files: ObservableObject { @Published var ids = ["a", "b"] }
    struct Probe: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }
    /// The row of the composer over its Send button, with the same curves.
    struct Screen: View {
        @ObservedObject var files: Files
        let chips: [String: NSView], send: NSView
        let reduced: Bool
        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    if !files.ids.isEmpty {
                        HStack(spacing: 10) {
                            ForEach(files.ids, id: \.self) { id in
                                Probe(view: chips[id]!).frame(width: 64, height: 64)
                                    .transition(ComposerFilesMotion.file(reduced, .scale(scale: 0.5).combined(with: .opacity)))
                            }
                        }
                        .transition(ComposerFilesMotion.file(reduced, .opacity))
                    }
                }
                .animation(ComposerFilesMotion.places(reduced, .linear(duration: 1)), value: files.ids)
                Probe(view: send).frame(width: 32, height: 32)
                    .animation(ComposerFilesMotion.places(reduced, .linear(duration: 1)), value: files.ids.isEmpty)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private struct Seen { var a: CGRect?, b: CGRect?, send: CGRect }

    /// What stands where, one look per frame of 60 per second: before the change, then until `end` and for ten looks more.
    private func looks(reduced: Bool, from: [String], to: [String], until end: (Seen) -> Bool) async throws -> [Seen] {
        let files = Files(), chips = ["a": NSView(), "b": NSView()], send = NSView()
        files.ids = from
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 300, height: 300), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Screen(files: files, chips: chips, send: send, reduced: reduced))
        window.orderBack(nil)
        defer { window.close() }
        func place(_ v: NSView) -> CGRect? { v.window == nil ? nil : v.convert(v.bounds, to: nil) }
        func look() -> Seen { Seen(a: place(chips["a"]!), b: place(chips["b"]!), send: place(send) ?? .zero) }
        let limit = ContinuousClock.now + .seconds(30)
        while send.bounds.height != 32 || from.contains(where: { chips[$0]!.bounds.width != 64 }), .now < limit { try await Task.sleep(for: .milliseconds(16)) }
        try #require(send.bounds.height == 32, "the window was never laid out")
        var seen = [look()], after = 0
        withAnimation(ComposerFilesMotion.places(reduced, .linear(duration: 1))) { files.ids = to }
        while after < 10, .now < limit {
            try await Task.sleep(for: .milliseconds(16))
            seen.append(look())
            if after > 0 || end(seen.last!) { after += 1 }
        }
        #expect(after == 10, "the end never came")
        return seen
    }

    @Test func reduceMotionPutsTheNeighbourInPlaceAtOnce() async throws {
        let seen = try await looks(reduced: true, from: ["a", "b"], to: ["b"]) { $0.a == nil && $0.b?.minX == 0 }
        #expect(seen.allSatisfy { $0.b?.minX == 74 || $0.b?.minX == 0 }, "\(seen)")
        #expect(seen.allSatisfy { $0.a == nil || $0.b?.minX == 74 }, "the image that goes lies over its neighbour: \(seen)")
    }

    @Test func reduceMotionLeavesNothingOverTheField() async throws {
        let seen = try await looks(reduced: true, from: ["b"], to: []) { $0.b == nil }
        let (start, end) = (seen.first!.send.minY, seen.last!.send.minY)
        #expect(start != end)
        #expect(seen.allSatisfy { $0.send.minY == start || $0.send.minY == end }, "\(seen)")
        #expect(seen.allSatisfy { $0.b == nil || $0.send.minY == start }, "the last image lies over the field: \(seen)")
    }

    @Test func withoutReduceMotionTheyTravel() async throws {
        let seen = try await looks(reduced: false, from: ["a", "b"], to: ["b"]) { $0.a == nil && $0.b?.minX == 0 }
        #expect(seen.contains { ($0.b?.minX ?? 0) > 1 && ($0.b?.minX ?? 0) < 73 }, "\(seen)")
    }
}
#endif
