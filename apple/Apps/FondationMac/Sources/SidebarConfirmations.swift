import AppKit

/// Confirmations natives de la sidebar.
@MainActor
enum SidebarConfirmations {
    /// Réglage General → « Confirm thread unpinning ». Vrai si l'on peut désépingler.
    static func confirmUnpin(titles: [String]) -> Bool {
        guard UserDefaults.standard.bool(forKey: Pref.confirmUnpin) else { return true }
        let alert = NSAlert()
        if titles.count == 1 {
            alert.messageText = "Unpin chat \"\(titles[0].isEmpty ? "this chat" : titles[0])\"?"
            alert.informativeText = "This will move the chat out of your pinned section."
        } else {
            alert.messageText = "Unpin \(titles.count) chats?"
            alert.informativeText = "This will move the chats out of your pinned section."
        }
        alert.addButton(withTitle: "Unpin")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
