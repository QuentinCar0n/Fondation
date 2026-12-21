import FondationKit
import SwiftUI

/// Settings > Chat > While the agent is running (#11). The choice is the daemon's shared
/// `follow_up_mode`, the same as on the Mac. Without a daemon to save to, the old local choice.
struct MobileFollowUpSection: View {
    var store: FondationStoreViewModel?
    @Binding var localFollowUp: String

    var body: some View {
        if let store, store.settings != nil {
            MSSection("While the agent is running", footer: "Shared with your Mac. Long-press Send to pick the other option once.") {
                MSChoiceGroup(options: [
                    ("auto", "Decide for me", "A correction or addition (no, wait, also…) reaches the agent now. Anything else waits for its own turn."),
                    ("ask", "Ask each time", "Tap Send to choose Queue or Steer now."),
                    ("queue", "Always queue", "Your message waits and runs after the current turn finishes."),
                    ("steer", "Always steer", "Your message reaches the agent right away, changing what it is working on."),
                ], selection: store.followUpSetting) { value in
                    Task { await store.setFollowUpSetting(value) }
                }
            }
            .task { await store.migrateFollowUpSettingIfNeeded(oldKey: MobileFollowUp.oldSettingKey) }
        } else {
            MSSection("While the agent is running", footer: "Long-press Send to use the other option once.") {
                MSChoiceGroup(options: [("queue", "Queue", "Your message waits and runs after the current turn finishes."),
                                        ("steer", "Steer", "Your message reaches the agent right away, changing what it is working on.")],
                              selection: localFollowUp) { localFollowUp = $0 }
            }
        }
    }
}
