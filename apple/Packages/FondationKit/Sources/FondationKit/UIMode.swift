import SwiftUI

// Simple or advanced interface, the same on the Mac and on iOS.
//
// Simple (the default) keeps the screens short and easy to read. Advanced turns on every
// T3-parity setting and control, exactly as before simple mode existed. The choice lives in
// About ("Show advanced settings") and is stored under one defaults key on both platforms.
//
// Use:
//   if UIMode.isAdvanced { ... }                  // in code that is not a view
//   SomeControl().advancedOnly()                  // hidden in simple mode
//   SomeHint().simpleOnly()                       // shown only in simple mode
//   @AppStorage(UIMode.defaultsKey) var mode = UIMode.simple.rawValue   // a toggle

public enum UIMode: String, CaseIterable, Sendable {
    case simple, advanced

    /// Shared by the Mac and iOS apps.
    public static let defaultsKey = "fondation.ui.mode"

    public static var current: UIMode {
        get { UIMode(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .simple }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }

    public static var isAdvanced: Bool { current == .advanced }

    /// Title and detail of the About toggle, the same on both apps.
    public static let toggleTitle = "Show advanced settings"
    public static let toggleDetail = "Every setting and control, as in T3 Code. Off keeps Fondation simple."
}

/// Reads and changes the mode in a view; every view using it updates when it changes.
@propertyWrapper
public struct UIModeSetting: DynamicProperty {
    @AppStorage(UIMode.defaultsKey) private var raw = UIMode.simple.rawValue

    public init() {}

    public var wrappedValue: UIMode {
        get { UIMode(rawValue: raw) ?? .simple }
        nonmutating set { raw = newValue.rawValue }
    }

    /// For a Toggle: on means advanced.
    public var projectedValue: Binding<Bool> {
        let stored = $raw
        return Binding(get: { stored.wrappedValue == UIMode.advanced.rawValue },
                       set: { stored.wrappedValue = ($0 ? UIMode.advanced : UIMode.simple).rawValue })
    }
}

private struct UIModeGate: ViewModifier {
    @AppStorage(UIMode.defaultsKey) private var raw = UIMode.simple.rawValue
    let shownIn: UIMode

    func body(content: Content) -> some View {
        if (UIMode(rawValue: raw) ?? .simple) == shownIn { content }
    }
}

public extension View {
    /// Hidden in simple mode: the control belongs to the full T3-parity interface.
    func advancedOnly() -> some View { modifier(UIModeGate(shownIn: .advanced)) }

    /// Shown only in simple mode (a short replacement for an advanced control).
    func simpleOnly() -> some View { modifier(UIModeGate(shownIn: .simple)) }
}
