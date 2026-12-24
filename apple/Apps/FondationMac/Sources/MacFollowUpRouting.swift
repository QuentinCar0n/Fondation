import FondationKit
import SwiftUI

// Queue or Steer decided by the daemon (#11): the shared setting row and the mode a Mac send asks for.

extension ServerSettings {
    /// `follow_up_mode` with its default, for a settings binding.
    var followUpChoice: String {
        get { followUpMode ?? FollowUpSettingValue.auto }
        set { followUpMode = newValue }
    }
}

enum MacFollowUpMode {
    /// Mode sent with a message typed during a turn. Ask keeps the old manual choice: the local
    /// Steer / Queue preference, Cmd+Enter for the other one. Otherwise the daemon decides
    /// (`auto` follows the shared setting) and Cmd+Enter asks for the other one than it would pick.
    static func requested(setting: String, localPref: String, alternate: Bool) -> String {
        if setting == FollowUpSettingValue.ask {
            return FollowUpBehavior.resolve(pref: localPref, alternate: alternate).rawValue
        }
        return alternate ? "opposite" : "auto"
    }

    /// With "Send with: Command + Enter", Command-Shift-Return sends what is typed the other way. The same keys
    /// send the first queued message when the field is empty.
    static func sendsTyped(_ text: String, sendShortcut: String) -> Bool {
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        return sendShortcut == "cmdEnter" && flags.contains([.command, .shift])
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Settings > Chat > Follow-ups: the shared choice, and in Ask the default plus its shortcut.
struct FollowUpSettingsRows: View {
    @Bindable var store: FondationStoreViewModel
    @Binding var followUp: String
    let sendShortcut: String

    private var choice: Binding<String> { store.serverBinding(\.followUpChoice, fallback: FollowUpSettingValue.auto) }
    private var otherKeys: String {
        sendShortcut == "cmdEnter" ? "\(SettingsCopy.cmd) + Shift + Enter" : "\(SettingsCopy.cmd) + Enter"
    }

    var body: some View {
        SRow("While the agent is running", info: "Decide for me: a correction or addition (no, wait, also…) reaches the agent now, anything else waits for its own turn. Shared with your iPhone. Press \(otherKeys) to do the other one for one message.") {
            SPicker(value: choice, options: [("auto", "Decide for me"), ("ask", "Ask"), ("queue", "Always queue"), ("steer", "Always steer")],
                    width: 160, label: "While the agent is running")
                .accessibilityIdentifier("fd.settings.chat.followUpMode")
        }
        if choice.wrappedValue == FollowUpSettingValue.ask {
            SRow("Follow-up behavior", info: "Queue follow-ups while the agent runs or steer the current run. Press \(otherKeys) to do the opposite for one message.") {
                SPicker(value: $followUp, options: [("steer", "Steer"), ("queue", "Queue")], width: 160, label: "Follow-up behavior")
            }
        }
    }
}
