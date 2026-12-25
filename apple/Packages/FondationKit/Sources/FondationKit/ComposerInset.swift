import SwiftUI

/// Height of the composer over the end of the conversation, with what it holds. A file that comes or goes moves
/// the conversation on the curve of the composer; a typed line or another chat puts it in place at once (#25).
public struct ComposerInset: Equatable, Sendable {
    public var height: CGFloat
    /// Nil on the home: no conversation under the composer.
    public var draft: String?
    /// With the notice of a message that waits for them, which comes and goes on the same curve.
    public var files: Int

    public init(height: CGFloat, draft: String?, files: Int) {
        self.height = height
        self.draft = draft
        self.files = files
    }

    /// Nil: at once, always so with Reduce Motion.
    public func motion(after old: ComposerInset, reduceMotion: Bool) -> Animation? {
        draft == old.draft && files != old.files && !reduceMotion ? FMotion.spring : nil
    }
}

extension View {
    /// Keeps `inset` equal to the height of this composer while a conversation is under it. `files` is read
    /// here, not by the caller: an upload that moves forward does not redraw the window.
    public func composerInset(_ inset: Binding<CGFloat>, draft: String?, files: @escaping @MainActor () -> Int) -> some View {
        modifier(ComposerInsetReader(inset: inset, draft: draft, files: files))
    }
}

private struct ComposerInsetReader: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var inset: CGFloat
    let draft: String?
    let files: @MainActor () -> Int

    func body(content: Content) -> some View {
        let count = files()
        // Reduce Motion: a file that comes or goes puts the composer in place at once, like the conversation. Only the file fades.
        content.transaction(value: count) { if reduceMotion { $0.animation = nil } }
            .onGeometryChange(for: ComposerInset.self) { [draft, count] proxy in
            ComposerInset(height: proxy.size.height, draft: draft, files: count)
        } action: { old, new in
            guard new.draft != nil, abs(new.height - inset) > 0.5 else { return }
            withAnimation(new.motion(after: old, reduceMotion: reduceMotion)) { inset = new.height }
        }
    }
}

/// Draws `content` with the height of the composer, frame by frame while it moves: the end of the conversation
/// stays just above the composer, instead of jumping where it will be.
public struct ComposerInsetMotion<Content: View>: View, @preconcurrency Animatable {
    private var height: CGFloat
    private let content: (CGFloat) -> Content

    public init(_ height: CGFloat, @ViewBuilder content: @escaping (CGFloat) -> Content) {
        self.height = height
        self.content = content
    }

    public var animatableData: CGFloat {
        get { height }
        set { height = newValue }
    }

    public var body: some View { content(height) }
}
