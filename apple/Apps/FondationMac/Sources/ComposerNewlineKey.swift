import SwiftUI

extension View {
    /// T3 composer: with the "Enter" send setting, ⇧Enter inserts a line break instead of sending.
    /// A vertical SwiftUI TextField submits on every Return (⇧ included), so ⇧Return is caught here first.
    /// With the "⌘ + Enter" setting, plain Enter already inserts a line break (onSubmit) and ⌘Enter sends.
    func composerShiftReturnNewline(text: Binding<String>) -> some View {
        onKeyPress(.return, phases: .down) { press in
            guard press.modifiers.contains(.shift), !press.modifiers.contains(.command) else { return .ignored }
            text.wrappedValue += "\n"
            return .handled
        }
    }
}
