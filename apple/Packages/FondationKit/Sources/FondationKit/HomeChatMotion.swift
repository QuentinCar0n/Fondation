import SwiftUI

/// The change between the home and a chat in one window (Mac). The usual curves move and fade. Reduce Motion: every part
/// has its place in the first frame, what comes fades in there, and what goes leaves at once instead of sliding away (#26).
@MainActor public enum HomeChatMotion {
    /// The conversation, under the composer. Nil: at once.
    public static func conversation(_ reduceMotion: Bool) -> Animation? { ComposerFilesMotion.places(reduceMotion, FMotion.fade) }

    /// The column of the composer, with the greeting, the banners and the row below. Nil: at once.
    public static func column(_ reduceMotion: Bool) -> Animation? { ComposerFilesMotion.places(reduceMotion, FMotion.travel) }

    /// A part that only one of the two screens has.
    public static func part(_ reduceMotion: Bool) -> AnyTransition { ComposerFilesMotion.file(reduceMotion, .opacity) }
}
