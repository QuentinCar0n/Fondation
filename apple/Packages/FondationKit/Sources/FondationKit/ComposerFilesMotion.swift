import SwiftUI

/// How the files of a composer come and go (#25). With Reduce Motion every place changes at once: a file that comes fades in
/// at its place, and one that goes is gone, so it lies neither over its neighbour nor over the text of the field.
public enum ComposerFilesMotion {
    /// The curve of the places. Nil: at once.
    public static func places(_ reduceMotion: Bool, _ usual: Animation) -> Animation? { reduceMotion ? nil : usual }

    public static func file(_ reduceMotion: Bool, _ usual: AnyTransition) -> AnyTransition {
        reduceMotion ? .asymmetric(insertion: .opacity.animation(FMotion.fade), removal: .identity) : usual
    }
}
