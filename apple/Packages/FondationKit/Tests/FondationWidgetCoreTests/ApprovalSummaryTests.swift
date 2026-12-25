import Testing
@testable import FondationWidgetCore

/// [CORE-1] The card header in plain words, and the only amber of an open card.
@Suite struct ApprovalSummaryTests {
    @Test func aTitleFondationWritesReadsAsPlainWords() {
        let s = ApprovalSummary.of(title: "Run command", command: "git push origin main")
        #expect(s.kind == .command && s.headline == "Run a command" && s.systemImage == "terminal")
        #expect(s.request == nil && !s.givesNoDetail && s.risk == nil)
        #expect(ApprovalSummary.of(title: "Edit file", command: "src/main.rs").headline == "Edit a file")
        #expect(ApprovalSummary.of(title: "Write file", command: "/a b/notes.md").headline == "Write a file")
        #expect(ApprovalSummary.of(title: "Read file", command: nil, path: "README.md").headline == "Read a file")
    }

    /// Paths first, then the reason after an empty line.
    @Test func filesAreCounted() {
        #expect(ApprovalSummary.of(title: "Edit files", command: "a.swift\nb.swift\nc.swift").headline == "Edit 3 files")
        #expect(ApprovalSummary.of(title: "Edit files", command: "a b.swift\nc.swift\n\nThe tests need them").headline == "Edit 2 files")
        #expect(ApprovalSummary.of(title: "Edit file", command: "Write access under /w").headline == "Edit files")
    }

    @Test func aLongTitleGoesWholeInItsBox() {
        let long = "Write the notes of the week in " + String(repeating: "a/long/folder/", count: 40)
        let s = ApprovalSummary.of(title: long, command: nil)
        #expect(s.headline == "Allow an action" && s.request == long.trimmingCharacters(in: .whitespaces) && !s.givesNoDetail)
        #expect(ApprovalSummary.of(title: "One line\nand another", command: "ls").request == "One line\nand another")
        #expect(ApprovalSummary.of(title: String(repeating: "word ", count: 24), command: nil).request == nil)
    }

    @Test(arguments: [nil, "  ", "Allow tool call", "Approval", "Edit files", "Run command", "bash"] as [String?])
    func aRequestWithNoDetailSaysSo(title: String?) {
        let s = ApprovalSummary.of(title: title, command: nil)
        #expect(s.givesNoDetail)
        #expect(!ApprovalSummary.of(title: title, command: "ls").givesNoDetail)
        #expect(["Allow an action", title].contains(s.headline))
    }

    @Test func oneTextHoldsTheTitleAndTheCommand() {
        #expect(ApprovalSummary.text(title: "Run command", command: "ls") == "ls")
        #expect(ApprovalSummary.text(title: "ls", command: "ls") == "ls")
        #expect(ApprovalSummary.text(title: "Use mcp__notes__add", command: #"{"a":1}"#) == #"Use mcp__notes__add: {"a":1}"#)
        #expect(ApprovalSummary.text(title: "Use mcp__notes__list", command: nil) == "Use mcp__notes__list")
        #expect(ApprovalSummary.text(title: " ", command: nil) == nil)
    }

    @Test func aCutTextEndsWithItsSign() {
        #expect(ApprovalSummary.cut("make test", max: 20) == "make test")
        #expect(ApprovalSummary.cut("make test\nmake all", max: 20) == "make test…")
        #expect(ApprovalSummary.cut("make test\nmake all", max: 20, lines: 2) == "make test\nmake all")
        #expect(ApprovalSummary.cut(String(repeating: "x", count: 21), max: 20) == String(repeating: "x", count: 19) + "…")
        #expect(ApprovalSummary.cut(String(repeating: "x", count: 20) + "\ny", max: 20).count == 20)
    }

    /// A place offers Allow for a request of exactly its size, and not for one character or one line more.
    @Test func aPlaceKnowsWhenTheRequestIsWhole() {
        for (room, characters, lines) in [(ApprovalExcerpt.Room.activity, 60, 1), (.notification, 150, 4), (.shortcut, 600, 12)] {
            let full = String(repeating: "x", count: characters)
            #expect(ApprovalExcerpt(full, room: room) == ApprovalExcerpt(full + " \n", room: room))
            #expect(ApprovalExcerpt(full, room: room).isWhole)
            let more = ApprovalExcerpt(full + "x", room: room)
            #expect(!more.isWhole && more.text.count == characters && more.text.hasSuffix("…"))
            let rows = Array(repeating: "x", count: lines).joined(separator: "\n")
            #expect(ApprovalExcerpt(rows, room: room).isWhole)
            #expect(!ApprovalExcerpt(rows + "\nx", room: room).isWhole)
        }
        #expect(ApprovalExcerpt(title: "Run command", command: "ls", room: .activity) == ApprovalExcerpt("ls", room: .activity))
        #expect(ApprovalExcerpt(title: "bash", command: nil, room: .activity)?.isWhole == false, "no detail to read")
        #expect(ApprovalExcerpt(title: nil, command: nil, room: .activity) == nil)
    }

    @Test func destructiveCommands() {
        let risky = [
            "rm -rf build", "rm -r ./tmp", "cd x && rm -f a.txt", "git push --force origin main",
            "git push -f", "git push origin +main", "git reset --hard HEAD~1", "git clean -fdx",
            "git branch -D feature", "sudo make install", "dd if=/dev/zero of=/dev/disk2",
            "psql -c 'DROP TABLE users'", "chmod -R 777 .",
        ]
        for c in risky { #expect(ApprovalSummary.risk(command: c, path: nil) == .destructive, "\(c)") }
        let calm = [
            "git push origin main", "python3 -m unittest", "ls -la", "git branch -d merged",
            "npm run format", "grep -rn foo src",
        ]
        for c in calm { #expect(ApprovalSummary.risk(command: c, path: nil) == nil, "\(c)") }
    }

    @Test func outsideTheProject() {
        #expect(ApprovalSummary.risk(command: "cat /etc/hosts", path: nil) == .outsideWorkspace)
        #expect(ApprovalSummary.risk(command: nil, path: "~/.ssh/config") == .outsideWorkspace)
        #expect(ApprovalSummary.risk(command: "cp a.txt ~/Library/Preferences/", path: nil) == .outsideWorkspace)
        #expect(ApprovalSummary.risk(command: "cat src/etc/notes.md", path: nil) == nil)
        #expect(ApprovalSummary.risk(command: nil, path: nil) == nil)
        // Destructive wins.
        #expect(ApprovalSummary.risk(command: "sudo rm -rf /usr/local/x", path: nil) == .destructive)
        #expect(ApprovalSummary.Risk.destructive.label == "Can't be undone")
        #expect(ApprovalSummary.Risk.outsideWorkspace.label == "Outside the project folder")
    }
}
