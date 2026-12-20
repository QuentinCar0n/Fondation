import SwiftUI

/// "Diff colors" (Mac Settings > Diffs, key `pref.diff.colors`): colors of added and removed lines and of
/// the +N and -N change counts. Error text keeps `FStyle.removed` whatever the choice.
public enum DiffColorChoice: String, Sendable, CaseIterable {
    case redGreen = "red-green"
    case blueOrange = "blue-orange"

    public static let key = "pref.diff.colors"

    public init(stored: String?) { self = stored.flatMap(Self.init(rawValue:)) ?? .redGreen }

    /// The choice saved on this device (red and green when none, and on iPhone).
    public static var current: DiffColorChoice { DiffColorChoice(stored: UserDefaults.standard.string(forKey: key)) }

    public var addedHex: UInt32 { self == .blueOrange ? 0x3B82F6 : 0x7DCA96 }
    public var removedHex: UInt32 { self == .blueOrange ? 0xF97316 : 0xE5646B }
}

public extension FStyle {
    /// Added lines and counts in diffs, following "Diff colors".
    static var diffAdded: Color { hex(DiffColorChoice.current.addedHex) }
    /// Removed lines and counts in diffs, following "Diff colors".
    static var diffRemoved: Color { hex(DiffColorChoice.current.removedHex) }
}
