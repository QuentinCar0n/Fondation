import SwiftUI
#if os(iOS)
import UIKit
#endif

// The app's haptic vocabulary, from the lightest to the strongest. Every haptic goes through it
// (UIKit generators and `sensoryFeedback` are not called directly), so the "Haptics" switch in
// Settings > General turns them all off. On the Mac every call is a no-op.
//
// Strong moments (design review IOS-7) have a name, so each call site says what happened, not
// which vibration to play:
//
//   Moment          Haptic      Animation (MobileMotion)
//   send            confirm     bubble rises from the composer, spring
//   stop            confirm     Stop becomes Send, symbol replace
//   approve         success     card folds into a gray line, snappy
//   decline         warning     same
//   turnDone        success     once per turn, app in the foreground
//   failure         error       error card moves in from the bottom
//   switchChoice    select      tab, segment, Mac, fade
//   swipe           confirm     full swipe action, system

@MainActor
public enum Haptics {
    /// UserDefaults key of the Haptics switch (Settings > General).
    public static let settingKey = "fondation.mobile.haptics"

    /// The six feedback levels, lightest first.
    public enum Level: String, Sendable, CaseIterable {
        case tap, select, confirm, success, warning, error
    }

    /// Named moments of the reference table.
    public enum Moment: String, Sendable, CaseIterable {
        case send, stop, approve, decline, turnDone, failure, switchChoice, swipe

        public var level: Level {
            switch self {
            case .send, .stop, .swipe: .confirm
            case .approve, .turnDone: .success
            case .decline: .warning
            case .failure: .error
            case .switchChoice: .select
            }
        }

        /// The moment a run state change of the open thread calls for: `turnDone` when a turn ends
        /// normally, `failure` when it fails, nil otherwise (still working, waiting, stopped by the user).
        public static func turnEnd(from old: String, to new: String) -> Moment? {
            let working: Set<String> = ["starting", "running", "compacting", "awaiting_checkpoint",
                                        "awaiting_input", "awaiting_approval"]
            guard working.contains(old), !working.contains(new) else { return nil }
            if ["idle", "completed", "settled"].contains(new) { return .turnDone }
            if ["failed", "errored"].contains(new) { return .failure }
            return nil
        }

        /// Approve or decline, from the mode an approval answer sends ("once", "session", "deny").
        public static func approval(mode: String) -> Moment {
            ["deny", "decline", "reject", "cancel"].contains(mode.lowercased()) ? .decline : .approve
        }
    }

    /// On unless the user turned haptics off in Settings.
    public static var enabled: Bool {
        UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true
    }

    /// A strong moment of the reference table.
    public static func play(_ moment: Moment) { play(moment.level) }

    public static func play(_ level: Level) {
        switch level {
        case .tap: tap()
        case .select: select()
        case .confirm: confirm()
        case .success: success()
        case .warning: warning()
        case .error: error()
        }
    }

    /// A frequent gesture: a chip, a toggle, a row tap, a long press that copies.
    public static func tap() {
        #if os(iOS)
        impact(.light)
        #endif
    }

    /// Moving between choices: a tab, a picker, a segment.
    public static func select() {
        #if os(iOS)
        guard enabled else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
    }

    /// A firm action the user means: send, stop.
    public static func confirm() {
        #if os(iOS)
        impact(.medium)
        #endif
    }

    public static func success() { notify(.success) }
    public static func warning() { notify(.warning) }
    public static func error() { notify(.error) }

    #if os(iOS)
    private static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard enabled else { return }
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred()
    }
    #endif

    private static func notify(_ level: Level) {
        #if os(iOS)
        guard enabled else { return }
        let type: UINotificationFeedbackGenerator.FeedbackType = level == .success ? .success : level == .warning ? .warning : .error
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(type)
        #endif
    }
}

// MARK: - SwiftUI

private struct HapticPicked<Value: Equatable>: ViewModifier {
    let trigger: Value
    let pick: (Value, Value) -> Haptics.Level?

    func body(content: Content) -> some View {
        content.onChange(of: trigger) { old, new in
            if let level = pick(old, new) { Haptics.play(level) }
        }
    }
}

private struct HapticOnChange<Value: Equatable>: ViewModifier {
    let level: Haptics.Level
    let trigger: Value
    let condition: ((Value, Value) -> Bool)?

    func body(content: Content) -> some View {
        content.onChange(of: trigger) { old, new in
            if condition?(old, new) ?? true { Haptics.play(level) }
        }
    }
}

public extension View {
    /// `sensoryFeedback` that goes through `Haptics` and so respects the Haptics switch.
    /// Fires when `trigger` changes and `condition(old, new)` holds (always when nil).
    func haptic<Value: Equatable>(_ level: Haptics.Level, trigger: Value,
                                  condition: ((Value, Value) -> Bool)? = nil) -> some View {
        modifier(HapticOnChange(level: level, trigger: trigger, condition: condition))
    }

    /// The level is picked from the change; nil plays nothing.
    func haptic<Value: Equatable>(trigger: Value, _ pick: @escaping (Value, Value) -> Haptics.Level?) -> some View {
        modifier(HapticPicked(trigger: trigger, pick: pick))
    }

    /// Same, for a named moment of the reference table.
    func haptic<Value: Equatable>(_ moment: Haptics.Moment, trigger: Value,
                                  condition: ((Value, Value) -> Bool)? = nil) -> some View {
        modifier(HapticOnChange(level: moment.level, trigger: trigger, condition: condition))
    }
}
