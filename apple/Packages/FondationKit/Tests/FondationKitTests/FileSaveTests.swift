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
        return (200, try! JSONSerialization.data(withJSONObject: [
            "path": "a.txt", "content": text, "size_bytes": text.utf8.count, "is_binary": false] as [String: Any]))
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
