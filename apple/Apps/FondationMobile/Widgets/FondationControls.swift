import AppIntents
import SwiftUI
import WidgetKit

// Controls for Control Center, the Lock Screen and the Action button (iOS 18, the app's minimum; #3).

struct DictateChatControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.ultra.fondation.control.dictate") {
            ControlWidgetButton(action: OpenNewChatControlIntent(.dictating)) {
                Label("Dictate Chat", systemImage: "mic")
            }
        }
        .displayName("Dictate Chat")
        .description("Starts a new chat with dictation on.")
    }
}

struct NewChatControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.ultra.fondation.control.new-chat") {
            ControlWidgetButton(action: OpenNewChatControlIntent(.writing)) {
                Label("New Chat", systemImage: "square.and.pencil")
            }
        }
        .displayName("New Chat")
        .description("Starts a new chat.")
    }
}
