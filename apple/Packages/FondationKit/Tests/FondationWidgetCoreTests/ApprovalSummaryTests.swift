import Testing
@testable import FondationWidgetCore

/// [CORE-1] The card header in plain words, and the only amber of an open card.
@Suite struct ApprovalSummaryTests {
    @Test func commandReadsAsRunACommand() {
        let s = ApprovalSummary.of(title: "Exécuter la commande shell", command: "git push origin main")
        #expect(s.kind == .command)
        #expect(s.headline == "Run a command")
        #expect(s.systemImage == "terminal")
        // A short title that only restates the kind is not repeated under the headline.
        #expect(s.subtitle == nil)
        #expect(s.risk == nil)
    }

    @Test func informativeTitleStaysAsSubtitle() {
        let s = ApprovalSummary.of(title: "Run the unit tests to check the parser fix", command: "python3 -m unittest")
        #expect(s.headline == "Run a command")
        #expect(s.subtitle == "Run the unit tests to check the parser fix")
        #expect(ApprovalSummary.of(title: "ls", command: "ls").subtitle == nil)
    }

    @Test func filesAreCounted() {
        let one = ApprovalSummary.of(title: "Apply patch", command: nil, path: "src/main.rs")
        #expect(one.kind == .fileEdit && one.headline == "Edit a file")
        let three = ApprovalSummary.of(title: "Edit files", command: nil, path: "a.swift\nb.swift\n\nc.swift")
        #expect(three.headline == "Edit 3 files")
        #expect(three.subtitle == nil)
        let read = ApprovalSummary.of(title: "Read file", command: nil, path: "README.md")
        #expect(read.kind == .fileRead && read.headline == "Read a file")
        // A file change whose target arrives in `command` (paths only) is still an edit.
        let edit = ApprovalSummary.of(title: "File change", command: "a.txt\nb.txt")
        #expect(edit.kind == .fileEdit && edit.headline == "Edit 2 files")
    }

    @Test func otherKeepsTheTitle() {
        let s = ApprovalSummary.of(title: "Use the browser", command: nil)
        #expect(s.kind == .other && s.headline == "Use the browser" && s.subtitle == nil)
        #expect(ApprovalSummary.of(title: "  ", command: nil).headline == "Allow an action")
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
