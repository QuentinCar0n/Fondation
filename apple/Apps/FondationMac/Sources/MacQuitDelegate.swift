import AppKit
import FondationKit

/// Quitting the Mac app, whatever asked for it: ⌘Q, the menu, the Dock, an update, a log out.
/// Words typed over a file and not saved: Save, Don't Save or Cancel, as in every Mac app.
@MainActor
final class MacQuitDelegate: NSObject, NSApplicationDelegate {
    static weak var store: FondationStoreViewModel?
    private static var relaunches = false
    private enum Answer { case save, dontSave, cancel }
    /// The question is on screen, or its save is on its way: a second ⌘Q asks nothing more.
    private var asking = false

    /// Quits, then opens the app again. Not when the person cancels.
    static func relaunch() {
        relaunches = true
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !asking else { return .terminateCancel }
        guard let store = Self.store, let question = store.quitQuestion else { return .terminateNow }
        asking = true
        switch ask(question) {
        case .dontSave:
            return .terminateNow
        case .cancel:
            stay()
            return .terminateCancel
        case .save:
            Task {
                let saved = await store.saveUnsavedFiles()
                if !saved {
                    stay()
                    let edit = store.unsavedFileEdits.first
                    ToastCenter.shared.show(.error, "Could not save \(((edit?.path ?? "the file") as NSString).lastPathComponent)", description: edit?.failure)
                }
                sender.reply(toApplicationShouldTerminate: saved)
            }
            return .terminateLater
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard Self.relaunches else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; open \"\(Bundle.main.bundlePath)\""]
        try? task.run()
    }

    private func stay() {
        asking = false
        Self.relaunches = false
    }

    private func ask(_ question: String) -> Answer {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = question
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel") // Escape
        alert.addButton(withTitle: "Don't Save").hasDestructiveAction = true
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .save
        case .alertThirdButtonReturn: return .dontSave
        default: return .cancel
        }
    }
}
