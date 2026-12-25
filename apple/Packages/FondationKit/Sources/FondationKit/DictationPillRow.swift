#if os(macOS)
import SwiftUI

/// The microphone of the Mac composer, with the cross at its left during a take. Command Shift D is a click on the
/// microphone, in the take too: it starts it, then ends it and keeps the words (#20). SwiftUI gives a shortcut set on a
/// group to the first button of the group, here the cross, so the cross refuses every shortcut.
public struct DictationPillRow<Cross: View, Microphone: View>: View {
    private let live: Bool
    private let crossTransition: AnyTransition
    private let cross: Cross
    private let microphone: Microphone

    public init(live: Bool, crossTransition: AnyTransition = .opacity, @ViewBuilder cross: () -> Cross, @ViewBuilder microphone: () -> Microphone) {
        self.live = live
        self.crossTransition = crossTransition
        self.cross = cross()
        self.microphone = microphone()
    }

    public var body: some View {
        HStack(spacing: 0) {
            if live { cross.keyboardShortcut(nil).transition(crossTransition) }
            microphone.dictationShortcut()
        }
    }
}

/// A shortcut held down repeats, and each repeat is one more click: only the first one counts, or the take would start and
/// end several times a second and cut the words.
public enum DictationHeldKey {
    public static func repeats(_ event: NSEvent?) -> Bool { event?.type == .keyDown && event?.isARepeat == true }
}

public extension View {
    /// Command Shift D, for the one button that starts or ends a dictation.
    func dictationShortcut() -> some View { keyboardShortcut("d", modifiers: [.command, .shift]) }
}
#endif
