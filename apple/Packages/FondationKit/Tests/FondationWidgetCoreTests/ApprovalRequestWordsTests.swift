import Testing
@testable import FondationWidgetCore

/// The headline of a request is its title, in its own words, whatever words are in it.
@Suite struct ApprovalRequestWordsTests {
    @Test(arguments: [
        ("Use mcp__mail__mark_all_read", nil),
        ("Use mcp__notes__create_page", #"{"title":"a b"}"#),
        ("Use mcp__ops__run_job", #"{"id":"a b"}"#),
        ("Use mcp__a_long_server_name__create_everything_again", nil),
        ("Use mcp__shop__list", nil),
        ("Use mcp__shop__list", #"{"id":"a b"}"#),
        ("Use create_note from notes", nil),
        ("Use create_note from notes", #"{"path":"/a/b"}"#),
        ("Allow network access", "curl example.com"),
        ("Write src/main.rs", nil),
        ("Write src/main.rs", "src/main.rs"),
        ("ls ~/profile", nil),
        ("Open the profile page", nil),
        ("Run the unit tests to check the parser fix", "python3 -m unittest"),
        ("bash", nil),
    ] as [(String, String?)])
    func theTitleIsTheHeadline(title: String, command: String?) {
        #expect(ApprovalSummary.of(title: title, command: command).headline == title)
    }

    @Test func aTitleThatIsTheCommandIsNotRepeated() {
        #expect(ApprovalSummary.of(title: "ls ~/profile", command: "ls ~/profile").headline == "Allow an action")
    }

    /// With no command, the risk is read in the title.
    @Test func theRiskIsReadInTheTitle() {
        #expect(ApprovalSummary.of(title: "git reset --hard", command: nil).risk == .destructive)
        #expect(ApprovalSummary.of(title: "Write ~/Library/notes.txt", command: nil).risk == .outsideWorkspace)
        #expect(ApprovalSummary.of(title: "Write src/main.rs", command: nil).risk == nil)
    }
}
