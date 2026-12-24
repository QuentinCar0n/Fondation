import Foundation
import Observation
import SwiftUI

/// The text a person types over a project file. The store holds it until it is saved or cancelled:
/// opening another file, closing the panel or a failed save never drops it.
@MainActor @Observable public final class FileEdit: Identifiable {
    public let projectId: String
    public let path: String
    public var text: String
    /// What the file holds, as far as this editor knows.
    fileprivate(set) var savedText: String
    public fileprivate(set) var isSaving = false
    /// Why the last save did not happen, in one line.
    public fileprivate(set) var failure: String?
    /// Set when the app holds only a part of the file: a save would cut the rest.
    fileprivate let refusal: String?

    init(projectId: String, file: FileContent) {
        self.projectId = projectId
        path = file.path
        text = file.content
        savedText = file.content
        refusal = file.editRefusal
    }
}

extension FileContent {
    /// Why this file cannot be edited, in one line. Nil when the app holds every byte of it.
    /// The machine sends the first 512 KiB, and puts a sign in place of what is not UTF-8.
    public var editRefusal: String? {
        let held = UInt64(content.utf8.count)
        if !isBinary, held == sizeBytes { return nil }
        return !isBinary && held < sizeBytes ? "This file is too large to edit here" : "This file is not UTF-8 text"
    }
}

extension FondationStoreViewModel {
    /// The editor open on this file, if any.
    public func fileEdit(projectId: String?, path: String) -> FileEdit? {
        fileEdits.first { $0.projectId == projectId && $0.path == path }
    }

    public func startFileEdit(projectId: String, file: FileContent) {
        guard file.editRefusal == nil, fileEdit(projectId: projectId, path: file.path) == nil else { return }
        fileEdits.append(FileEdit(projectId: projectId, file: file))
    }

    public func cancelFileEdit(_ edit: FileEdit) {
        fileEdits.removeAll { $0 === edit }
    }

    /// Another file is opened: an editor where nothing was typed closes, the others wait for the person.
    public func closeUntouchedFileEdits() {
        fileEdits.removeAll { !$0.isSaving && $0.text == $0.savedText }
    }

    /// Saves the text, then closes the editor. It stays open when the save fails, and when the
    /// text changed while the save was on its way.
    public func saveFileEdit(_ edit: FileEdit) async {
        guard !edit.isSaving else { return }
        if let refusal = edit.refusal {
            edit.failure = refusal
            return
        }
        edit.isSaving = true
        edit.failure = nil
        defer { edit.isSaving = false }
        let sent = edit.text
        if let failure = await saveFile(projectId: edit.projectId, path: edit.path, content: sent) {
            edit.failure = failure
            return
        }
        edit.savedText = sent
        // Read again only the file on screen: another one may have been opened meanwhile.
        if selectedFileContent?.path == edit.path { await readFile(projectId: edit.projectId, path: edit.path) }
        if edit.text == sent { cancelFileEdit(edit) }
    }

    /// Writes a project file. Nil when the machine wrote it, else the reason in one line.
    func saveFile(projectId: String, path: String, content: String) async -> String? {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/projects/\(projectId)/file"))
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["path": path, "content": content])
        let answer = try? await daemonData(for: req)
        let status = (answer?.1 as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            return Self.actionFailureMessage(status: status, body: answer?.0 ?? Data())
        }
        if let tid = selectedThreadId { await refreshDiff(threadId: tid) }
        return nil
    }
}

/// "Edit file" in the file menu. When the app does not hold the whole file, the line below says why.
struct FileEditMenuItem: View {
    let store: FondationStoreViewModel
    let projectId: String
    let file: FileContent

    var body: some View {
        Button("Edit file") { store.startFileEdit(projectId: projectId, file: file) }
            .disabled(file.editRefusal != nil)
        if let why = file.editRefusal { Text(why) }
    }
}
