import CoreGraphics

/// The composer of a narrow chat column on the Mac: one short bar, until something opens the full field.
public struct ShortComposer: Equatable, Sendable {
    /// Width under which the bar replaces the empty field. Chat width "Compact" (600) is always under it.
    public static let limit: CGFloat = 640
    /// The full field was opened.
    public var isOpen = false
    private var asksDictation = false

    public init() {}

    /// `keepsField`: the full field holds something the bar cannot show. `dictating`: only the full field can stop a take.
    public func isShort(width: CGFloat, draft: String, keepsField: Bool, dictating: Bool) -> Bool {
        width < Self.limit && !isOpen && !keepsField && !dictating && !draft.contains(" ") && !draft.contains("\n")
    }

    /// The microphone of the bar: the full field opens, then the dictation starts in it.
    public mutating func dictate() {
        isOpen = true
        asksDictation = true
    }

    /// True once, for the field that has just appeared.
    public mutating func takeDictation() -> Bool {
        defer { asksDictation = false }
        return asksDictation
    }

    public mutating func changeChat(width: CGFloat) {
        asksDictation = false
        if width < Self.limit { isOpen = false }
    }
}
