import Foundation
import Testing
@testable import FondationKit

// JSON tel que renvoyé par merge_conflicts.rs (voir crates/fondation-remote/tests/merge_conflicts_e2e.rs).
@Test func decodesConflictStateAndTitle() throws {
    let json = """
    {"operation":"rebase","ours_label":"main","theirs_label":"abc123 feature","step":1,"total_steps":3,
     "files":[{"path":"a.txt","kind":"both-modified","resolved":false},{"path":"b.txt","kind":"deleted-by-us","resolved":true}],
     "unresolved":1,"can_continue":false}
    """
    let s = try JSONDecoder().decode(MergeConflictState.self, from: Data(json.utf8))
    #expect(s.inProgress)
    #expect(s.title == "Rebasing onto main (step 1 of 3)")
    #expect(s.files[1].kindLabel == "Deleted by us")
    #expect(!s.canContinue)
    let merge = try JSONDecoder().decode(MergeConflictState.self, from: Data("""
    {"operation":"merge","ours_label":"main","theirs_label":"feature","step":null,"total_steps":null,"files":[],"unresolved":0,"can_continue":true}
    """.utf8))
    #expect(merge.title == "Merging feature into main")
}

@Test func decodesConflictSegments() throws {
    let json = """
    {"path":"a.txt","kind":"both-modified","resolved":false,"binary":false,"base":"1\\n2\\n","ours":"1\\nM\\n","theirs":"1\\nF\\n",
     "working":"x","segments":[{"kind":"common","text":"1\\n"},{"kind":"conflict","index":0,"ours":"M\\n","base":"2\\n","theirs":"F\\n"}],
     "conflict_count":1}
    """
    let d = try JSONDecoder().decode(MergeConflictFileDetail.self, from: Data(json.utf8))
    #expect(d.conflictCount == 1)
    #expect(d.segments[0] == .common("1\n"))
    #expect(d.segments[1] == .conflict(index: 0, ours: "M\n", base: "2\n", theirs: "F\n"))
}

@Test func pullSummaryTextsAreStable() throws {
    func s(_ json: String) throws -> GitPullSummary { try JSONDecoder().decode(GitPullSummary.self, from: Data(json.utf8)) }
    #expect(try s(#"{"status":"pulled","ref_name":"main","upstream_ref":"origin/main"}"#).description == "Updated main from origin/main")
    #expect(try s(#"{"status":"pulled","ref_name":"main","upstream_ref":null}"#).description == "Updated main from upstream")
    #expect(try s(#"{"status":"up_to_date","ref_name":"main","upstream_ref":null}"#).description == "main is already synchronized.")
}
