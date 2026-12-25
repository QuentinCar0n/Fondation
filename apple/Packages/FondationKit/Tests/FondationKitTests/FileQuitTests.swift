import Foundation
import Testing
@testable import FondationKit

/// Quitting with words typed over a file and not saved: the app asks, and only then.
extension ChatReliabilityClientTests {
    @MainActor @Suite(.serialized) struct FileQuit {
        func store(_ disk: FileSaveDisk, typed: [(project: String, path: String)]) -> FondationStoreViewModel {
            ChatReliabilityStub.reset { disk.answer($0) }
            let s = ChatReliabilityClientTests().store()
            for f in typed {
                s.startFileEdit(projectId: f.project, file: FileContent(path: f.path, content: "old", sizeBytes: 3, isBinary: false))
                s.fileEdit(projectId: f.project, path: f.path)!.text = "typed"
            }
            return s
        }

        @Test func nothingUnsavedAsksNothing() {
            let s = store(FileSaveDisk(), typed: [("p1", "a.txt")])
            s.fileEdits[0].text = "old"
            #expect(s.quitQuestion == nil, "an open editor with no new word")
            s.fileEdits = []
            #expect(s.quitQuestion == nil)
        }

        @Test func theQuestionNamesTheFileOrCountsThem() {
            #expect(store(FileSaveDisk(), typed: [("p1", "src/a.txt")]).quitQuestion == "Save the changes to “a.txt”?")
            let two = store(FileSaveDisk(), typed: [("p1", "a.txt"), ("p2", "a.txt")])
            #expect(two.quitQuestion == "Save the changes to 2 files?", "files of a project off screen count too")
        }

        @Test func saveWritesTheWords() async {
            let disk = FileSaveDisk()
            let s = store(disk, typed: [("p1", "a.txt")])
            #expect(await s.saveUnsavedFiles())
            #expect(disk.text == "typed")
            #expect(s.quitQuestion == nil)
        }

        @Test func aFailedSaveKeepsTheWordsAndSaysWhy() async {
            let disk = FileSaveDisk()
            disk.status = 400
            let s = store(disk, typed: [("p1", "a.txt")])
            #expect(await s.saveUnsavedFiles() == false)
            #expect(s.unsavedFileEdits.first?.text == "typed")
            #expect(s.unsavedFileEdits.first?.failure == "Permission denied")
        }

        @Test func aSaveOnItsWayIsWaitedFor() async {
            let disk = FileSaveDisk()
            let s = store(disk, typed: [("p1", "a.txt")])
            let edit = s.fileEdits[0]
            let first = Task { await s.saveFileEdit(edit) }
            while !edit.isSaving { await Task.yield() }
            edit.text = "typed more"
            #expect(await s.saveUnsavedFiles())
            await first.value
            #expect(disk.text == "typed more")
        }
    }
}
