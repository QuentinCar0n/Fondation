import AppKit

/// Confirmations natives de la sidebar (T3 `requestThreadUnpinConfirmation` : `localApi.dialogs.confirm`).
@MainActor
enum SidebarConfirmations {
    /// Réglage General → « Confirm thread unpinning ». Vrai si l'on peut désépingler.
    static func confirmUnpin(titles: [String]) -> Bool {
        guard UserDefaults.standard.bool(forKey: Pref.confirmUnpin) else { return true }
        let alert = NSAlert()
        if titles.count == 1 {
            alert.messageText = "Unpin thread \"\(titles[0].isEmpty ? "this thread" : titles[0])\"?"
            alert.informativeText = "This will move the thread out of your pinned section."
        } else {
            alert.messageText = "Unpin \(titles.count) threads?"
            alert.informativeText = "This will move the threads out of your pinned section."
        }
        alert.addButton(withTitle: "Unpin")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
