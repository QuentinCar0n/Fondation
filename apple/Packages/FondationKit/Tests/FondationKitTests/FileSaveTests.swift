import Foundation
import Testing
@testable import FondationKit

/// A file edited in the panel: the text a person typed is never lost to a save that did not happen.
extension ChatReliabilityClientTests {
    @MainActor @Suite(.serialized) struct FileSave {
        func editor(_ disk: FileSaveDisk) -> (FondationStoreViewModel, FileEdit) {
            ChatReliabilityStub.reset { disk.answer($0) }
            let s = ChatReliabilityClientTests().store()
            let file = FileContent(path: "a.txt", content: "old", sizeBytes: 3, isBinary: false)
            s.selectedFileContent = file
            s.startFileEdit(projectId: "p1", file: file)
            let edit = s.fileEdit(projectId: "p1", path: "a.txt")!
            edit.text = "typed"
            return (s, edit)
        }

        func puts() -> Int { ChatReliabilityStub.sent().filter { $0.method == "PUT" }.count }

        @Test func aRefusedSaveKeepsTheTextAndSaysWhy() async {
            let disk = FileSaveDisk()
            for (status, line) in [(500, "Your Mac ran into a problem. Try again in a moment."), (400, "Permission denied")] {
                disk.status = status
                let (s, edit) = editor(disk)
                await s.saveFileEdit(edit)
                #expect(s.fileEdit(projectId: "p1", path: "a.txt") === edit, "the editor stays open")
                #expect(edit.text == "typed")
                #expect(edit.failure == line)
                #expect(!edit.isSaving, "Save can be pressed again")
                #expect(s.selectedFileContent?.content == "old")
            }
        }

        @Test func aSaveWithoutAnAnswerKeepsTheTextAndSaysWhy() async {
            let (s, edit) = editor(FileSaveDisk())
            s.session = DeadStub.session()
            await s.saveFileEdit(edit)
            #expect(s.fileEdit(projectId: "p1", path: "a.txt") === edit)
            #expect(edit.text == "typed")
            #expect(edit.failure == "Your Mac can't be reached. Check that it's awake and that this device is online.")
        }

        @Test func aSaveThatWorksClosesTheEditorOnTheNewText() async {
            let disk = FileSaveDisk()
            disk.status = 500
            let (s, edit) = editor(disk)
            await s.saveFileEdit(edit)
            disk.status = 200
            await s.saveFileEdit(edit)
            #expect(edit.failure == nil)
            #expect(s.fileEdit(projectId: "p1", path: "a.txt") == nil)
            #expect(s.selectedFileContent?.content == "typed")
        }

        @Test func aSecondPressDuringASaveDoesNothing() async {
            let (s, edit) = editor(FileSaveDisk())
            async let first: Void = s.saveFileEdit(edit)
            async let second: Void = s.saveFileEdit(edit)
            _ = await (first, second)
            #expect(puts() == 1)
        }

        @Test func textTypedDuringASaveKeepsTheEditorOpen() async {
            let disk = FileSaveDisk()
            let (s, edit) = editor(disk)
            let save = Task { await s.saveFileEdit(edit) }
            while !edit.isSaving { await Task.yield() }
            edit.text = "typed more"
            await save.value
            #expect(disk.text == "typed")
            #expect(s.fileEdit(projectId: "p1", path: "a.txt")?.text == "typed more")
        }

        @Test func anotherFileOrARefreshKeepsTheTypedText() async {
            let (s, edit) = editor(FileSaveDisk())
            s.startFileEdit(projectId: "p1", file: FileContent(path: "b.txt", content: "b", sizeBytes: 1, isBinary: false))
            s.closeUntouchedFileEdits()
            #expect(s.fileEdit(projectId: "p1", path: "b.txt") == nil, "nothing was typed there")
            await s.readFile(projectId: "p1", path: "a.txt")
            #expect(s.fileEdit(projectId: "p1", path: "a.txt") === edit)
            #expect(edit.text == "typed")
            #expect(s.fileEdit(projectId: "p2", path: "a.txt") == nil, "the same path of another project is another file")
        }

        // MARK: A file the app does not hold whole

        /// The machine sends 512 KiB at most, and replaces what is not UTF-8.
        static let partial = [
            FileContent(path: "a.txt", content: "the first part", sizeBytes: 600_000, isBinary: false),
            FileContent(path: "a.txt", content: "caf\u{FFFD}", sizeBytes: 4, isBinary: false),
            FileContent(path: "a.txt", content: "", sizeBytes: 4, isBinary: true),
        ]

        @Test func onlyAWholeFileCanBeEdited() {
            #expect(Self.partial.map(\.editRefusal) == [
                "This file is too large to edit here", "This file is not UTF-8 text", "This file is not UTF-8 text"])
            #expect(FileContent(path: "a.txt", content: "caf\u{E9}\r\n", sizeBytes: 7, isBinary: false).editRefusal == nil)
            #expect(FileContent(path: "a.txt", content: "", sizeBytes: 0, isBinary: false).editRefusal == nil)
            let s = ChatReliabilityClientTests().store()
            for file in Self.partial {
                s.startFileEdit(projectId: "p1", file: file)
                #expect(s.fileEdits.isEmpty)
            }
        }

        @Test func aSaveOfAPartIsRefusedWhateverTheScreenDid() async {
            let disk = FileSaveDisk()
            ChatReliabilityStub.reset { disk.answer($0) }
            let s = ChatReliabilityClientTests().store()
            for file in Self.partial {
                let edit = FileEdit(projectId: "p1", file: file)
                edit.text += "typed"
                s.fileEdits = [edit]
                await s.saveFileEdit(edit)
                #expect(edit.failure == file.editRefusal)
                #expect(s.fileEdits.first === edit)
                #expect(edit.text == file.content + "typed")
            }
            #expect(puts() == 0)
            #expect(disk.text == "old", "the file on the machine is whole")
        }
    }
}

/// The machine's file: a PUT that answers 200 changes it, any other answer leaves it.
/// The stub asks for its answer on the network thread, the tests change it between two requests.
final class FileSaveDisk: @unchecked Sendable {
    var text = "old"
    var status = 200

    func answer(_ sent: ChatReliabilityStub.Sent) -> (Int, Data) {
        guard sent.path == "/api/projects/p1/file" else { return (404, Data()) }
        if sent.method == "PUT" {
            guard status == 200 else { return (status, Data("Permission denied".utf8)) }
            let body = try? JSONSerialization.jsonObject(with: sent.body) as? [String: String]
            text = body?["content"] ?? ""
            return (200, Data(#"{"ok":true}"#.utf8))
        }
        return (200, Self.file(text))
    }

    static func file(_ text: String) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "path": "a.txt", "content": text, "size_bytes": text.utf8.count, "is_binary": false] as [String: Any])
    }
}

/// A machine that never answers.
private final class DeadStub: URLProtocol, @unchecked Sendable {
    static func session() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [DeadStub.self]
        return URLSession(configuration: cfg)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)) }
    override func stopLoading() {}
}
