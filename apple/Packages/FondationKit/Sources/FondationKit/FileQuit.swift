import Foundation

/// Quitting with unsaved words. They live in memory only: nothing is written anywhere else.
extension FondationStoreViewModel {
    /// The files with words typed and not saved, of every project.
    public var unsavedFileEdits: [FileEdit] { fileEdits.filter { $0.text != $0.savedText } }

    /// The question to ask before quitting. Nil: nothing is unsaved, the app quits at once.
    public var quitQuestion: String? {
        let files = unsavedFileEdits
        guard let first = files.first else { return nil }
        return files.count == 1 ? "Save the changes to “\((first.path as NSString).lastPathComponent)”?"
            : "Save the changes to \(files.count) files?"
    }

    /// Saves them all. False: one was not saved, its editor keeps the words and says why.
    public func saveUnsavedFiles() async -> Bool {
        for edit in unsavedFileEdits {
            while edit.isSaving { try? await Task.sleep(for: .milliseconds(20)) }
            if edit.text != edit.savedText { await saveFileEdit(edit) }
        }
        return unsavedFileEdits.isEmpty
    }
}
