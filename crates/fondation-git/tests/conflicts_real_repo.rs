//! Conflits de merge et de rebase sur de vrais dépôts git temporaires.

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;
use std::process::Command;

use fondation_git::GitError;
use fondation_git::conflicts::{
    self, ConflictOperation, ConflictSegment, ResolveRequest, abort_operation, conflict_file,
    conflict_state, continue_operation, resolve, start_operation,
};

fn sh(dir: &Path, args: &[&str]) -> String {
    let out = Command::new("git")
        .current_dir(dir)
        .args(args)
        .env("GIT_AUTHOR_NAME", "t")
        .env("GIT_AUTHOR_EMAIL", "t@example.invalid")
        .env("GIT_COMMITTER_NAME", "t")
        .env("GIT_COMMITTER_EMAIL", "t@example.invalid")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).into_owned()
}

/// `git init` with LF line endings in the repository's own config, whatever the system or
/// global `core.autocrlf` (Git for Windows installs `true`): the expected texts are LF.
fn init(p: &Path) {
    sh(p, &["init", "-q", "-b", "main"]);
    sh(p, &["config", "core.autocrlf", "false"]);
    sh(p, &["config", "core.eol", "lf"]);
}

/// main : a.txt « 1 2 3 », puis `feature` change la ligne 2 en « F » et main en « M ».
/// Ajoute b.txt modifié sur feature et supprimé sur main (deleted-by-us côté merge).
fn repo() -> tempfile::TempDir {
    let d = tempfile::tempdir().unwrap();
    let p = d.path();
    init(p);
    sh(p, &["config", "user.name", "t"]);
    sh(p, &["config", "user.email", "t@example.invalid"]);
    sh(p, &["config", "commit.gpgsign", "false"]);
    fs::write(p.join("a.txt"), "1\n2\n3\n4\n5\n6\n7\n").unwrap();
    fs::write(p.join("b.txt"), "keep\n").unwrap();
    sh(p, &["add", "."]);
    sh(p, &["commit", "-qm", "base"]);
    sh(p, &["checkout", "-qb", "feature"]);
    fs::write(p.join("a.txt"), "1\nF\n3\n4\n5\nF6\n7\n").unwrap();
    fs::write(p.join("b.txt"), "changed on feature\n").unwrap();
    sh(p, &["commit", "-qam", "feature"]);
    sh(p, &["checkout", "-q", "main"]);
    fs::write(p.join("a.txt"), "1\nM\n3\n4\n5\nM6\n7\n").unwrap();
    sh(p, &["rm", "-q", "b.txt"]);
    sh(p, &["commit", "-qam", "main"]);
    d
}

#[test]
fn merge_conflict_detect_view_resolve_continue() {
    let d = repo();
    let p = d.path();
    let r = start_operation(p, "merge", "feature").unwrap();
    assert_eq!(r.outcome, "conflicts");
    let st = r.state;
    assert_eq!(st.operation, Some(ConflictOperation::Merge));
    assert_eq!(st.ours_label.as_deref(), Some("main"));
    assert_eq!(st.theirs_label.as_deref(), Some("feature"));
    assert_eq!(st.unresolved, 2);
    let kinds: BTreeMap<_, _> = st
        .files
        .iter()
        .map(|f| (f.path.clone(), f.kind.clone()))
        .collect();
    assert_eq!(kinds["a.txt"], "both-modified");
    assert_eq!(kinds["b.txt"], "deleted-by-us");
    assert!(!st.can_continue);

    // Vue ours / base / theirs et blocs.
    let detail = conflict_file(p, "a.txt").unwrap();
    assert_eq!(detail.base.as_deref(), Some("1\n2\n3\n4\n5\n6\n7\n"));
    assert_eq!(detail.ours.as_deref(), Some("1\nM\n3\n4\n5\nM6\n7\n"));
    assert_eq!(detail.theirs.as_deref(), Some("1\nF\n3\n4\n5\nF6\n7\n"));
    assert_eq!(detail.conflict_count, 2);
    assert!(detail.working.as_deref().unwrap().contains("<<<<<<<"));
    match &detail.segments[1] {
        ConflictSegment::Conflict {
            ours, base, theirs, ..
        } => {
            assert_eq!(
                (ours.as_str(), base.as_str(), theirs.as_str()),
                ("M\n", "2\n", "F\n")
            );
        }
        s => panic!("{s:?}"),
    }

    // Commit refusé tant qu'il reste des conflits.
    assert!(matches!(continue_operation(p), Err(GitError::Conflict(_))));

    // Choix par bloc : bloc 1 theirs, bloc 2 les deux.
    let st = resolve(
        p,
        &ResolveRequest {
            path: "a.txt".into(),
            choices: Some(vec!["theirs".into(), "both".into()]),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(
        fs::read_to_string(p.join("a.txt")).unwrap(),
        "1\nF\n3\n4\n5\nM6\nF6\n7\n"
    );
    assert_eq!(st.unresolved, 1);
    assert!(st.files.iter().any(|f| f.path == "a.txt" && f.resolved));

    // « Accept all » côté ours sur un fichier supprimé par ours : suppression.
    let st = resolve(
        p,
        &ResolveRequest {
            path: "b.txt".into(),
            side: Some("ours".into()),
            ..Default::default()
        },
    )
    .unwrap();
    assert!(!p.join("b.txt").exists());
    assert!(st.can_continue);

    let done = continue_operation(p).unwrap();
    assert_eq!(done.outcome, "done");
    assert_eq!(done.state.operation, None);
    assert!(done.state.files.is_empty());
    let parents = sh(p, &["log", "-1", "--format=%P"]);
    assert_eq!(parents.split_whitespace().count(), 2, "merge commit");
}

/// A user's `core.autocrlf=true` checkout (CRLF files, LF blobs): a resolution built from the
/// conflict view keeps CRLF in the file, as git's own checkout of each side does.
#[test]
fn autocrlf_checkout_keeps_crlf_through_the_conflict_view() {
    let d = repo();
    let p = d.path();
    sh(p, &["config", "core.autocrlf", "true"]);
    sh(p, &["config", "--unset", "core.eol"]);
    fs::remove_file(p.join("a.txt")).unwrap();
    sh(p, &["checkout", "--", "a.txt"]);
    let crlf = |s: &str| s.replace('\n', "\r\n");
    assert_eq!(
        fs::read_to_string(p.join("a.txt")).unwrap(),
        crlf("1\nM\n3\n4\n5\nM6\n7\n")
    );
    start_operation(p, "merge", "feature").unwrap();
    let detail = conflict_file(p, "a.txt").unwrap();
    assert_eq!(detail.conflict_count, 2);
    assert!(detail.working.as_deref().unwrap().contains("<<<<<<<"));
    resolve(
        p,
        &ResolveRequest {
            path: "a.txt".into(),
            choices: Some(vec!["theirs".into(), "both".into()]),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(
        fs::read_to_string(p.join("a.txt")).unwrap(),
        crlf("1\nF\n3\n4\n5\nM6\nF6\n7\n")
    );
    resolve(
        p,
        &ResolveRequest {
            path: "b.txt".into(),
            side: Some("theirs".into()),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(
        fs::read_to_string(p.join("b.txt")).unwrap(),
        crlf("changed on feature\n")
    );
    assert_eq!(continue_operation(p).unwrap().outcome, "done");
    assert!(sh(p, &["status", "--porcelain"]).trim().is_empty());
    assert_eq!(
        sh(p, &["show", "HEAD:a.txt"]),
        "1\nF\n3\n4\n5\nM6\nF6\n7\n",
        "the blob stays LF"
    );
}

fn resolve_with(p: &Path, path: &str, content: Option<&str>, choices: Option<&[&str]>) {
    resolve(
        p,
        &ResolveRequest {
            path: path.into(),
            content: content.map(str::to_string),
            choices: choices.map(|c| c.iter().map(|s| s.to_string()).collect()),
            ..Default::default()
        },
    )
    .unwrap();
}

/// A hand-made resolution takes the line ends of the file on disk when that file has one
/// kind: CRLF for a CRLF checkout, LF for an LF one, whatever the editor sent.
#[test]
fn content_resolution_takes_the_line_ends_of_the_file() {
    let d = repo();
    let p = d.path();
    sh(p, &["config", "core.autocrlf", "true"]);
    sh(p, &["config", "--unset", "core.eol"]);
    start_operation(p, "merge", "feature").unwrap();
    assert!(
        fs::read_to_string(p.join("a.txt"))
            .unwrap()
            .contains("\r\n")
    );
    resolve_with(p, "a.txt", Some("hand\nmade\r\nhere\n"), None);
    assert_eq!(
        fs::read_to_string(p.join("a.txt")).unwrap(),
        "hand\r\nmade\r\nhere\r\n"
    );

    let d = repo();
    let p = d.path();
    start_operation(p, "merge", "feature").unwrap();
    resolve_with(p, "a.txt", Some("hand\r\nmade\n"), None);
    assert_eq!(fs::read_to_string(p.join("a.txt")).unwrap(), "hand\nmade\n");
}

/// A file with both kinds of line ends is written as received (content) or as composed from
/// the blobs (choices): there is no one kind to follow.
#[test]
fn a_file_with_mixed_line_ends_is_written_as_given() {
    let d = repo();
    let p = d.path();
    start_operation(p, "merge", "feature").unwrap();
    let mixed = fs::read_to_string(p.join("a.txt"))
        .unwrap()
        .replacen('\n', "\r\n", 1);
    fs::write(p.join("a.txt"), &mixed).unwrap();
    resolve_with(p, "a.txt", Some("x\r\ny\n"), None);
    assert_eq!(fs::read_to_string(p.join("a.txt")).unwrap(), "x\r\ny\n");

    let d = repo();
    let p = d.path();
    start_operation(p, "merge", "feature").unwrap();
    let mixed = fs::read_to_string(p.join("a.txt"))
        .unwrap()
        .replacen('\n', "\r\n", 1);
    fs::write(p.join("a.txt"), &mixed).unwrap();
    resolve_with(p, "a.txt", None, Some(&["theirs", "both"]));
    assert_eq!(
        fs::read_to_string(p.join("a.txt")).unwrap(),
        "1\nF\n3\n4\n5\nM6\nF6\n7\n"
    );
}

#[test]
fn manual_edit_refuses_markers_then_accepts() {
    let d = repo();
    let p = d.path();
    start_operation(p, "merge", "feature").unwrap();
    // Marquer résolu sans toucher au fichier : refusé (marqueurs).
    let e = resolve(
        p,
        &ResolveRequest {
            path: "a.txt".into(),
            mark_only: true,
            ..Default::default()
        },
    )
    .unwrap_err();
    assert!(
        matches!(e, GitError::Conflict(ref m) if m.contains("conflict markers")),
        "{e}"
    );
    // Édition à la main.
    let st = resolve(
        p,
        &ResolveRequest {
            path: "a.txt".into(),
            content: Some("hand\n".into()),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(st.unresolved, 1);
    // Accept all theirs : b.txt revient avec le texte de feature.
    resolve(
        p,
        &ResolveRequest {
            path: "b.txt".into(),
            side: Some("theirs".into()),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(
        fs::read_to_string(p.join("b.txt")).unwrap(),
        "changed on feature\n"
    );
    assert!(conflict_state(p).unwrap().can_continue);
}

#[test]
fn abort_restores_previous_head() {
    let d = repo();
    let p = d.path();
    let before = sh(p, &["rev-parse", "HEAD"]);
    start_operation(p, "merge", "feature").unwrap();
    let r = abort_operation(p).unwrap();
    assert_eq!(r.state.operation, None);
    assert_eq!(sh(p, &["rev-parse", "HEAD"]), before);
    assert_eq!(
        fs::read_to_string(p.join("a.txt")).unwrap(),
        "1\nM\n3\n4\n5\nM6\n7\n"
    );
    assert!(sh(p, &["status", "--porcelain"]).trim().is_empty());
    assert!(matches!(abort_operation(p), Err(GitError::Conflict(_))));
}

#[test]
fn rebase_conflict_step_and_continue() {
    let d = repo();
    let p = d.path();
    sh(p, &["checkout", "-q", "feature"]);
    let r = start_operation(p, "rebase", "main").unwrap();
    assert_eq!(r.outcome, "conflicts");
    let st = r.state;
    assert_eq!(st.operation, Some(ConflictOperation::Rebase));
    assert_eq!(st.step, Some(1));
    assert_eq!(st.total_steps, Some(1));
    assert_eq!(st.ours_label.as_deref(), Some("main"));
    assert!(st.theirs_label.as_deref().unwrap().ends_with("feature"));
    // Pendant un rebase, ours = main (base visée), theirs = le commit rejoué.
    let detail = conflict_file(p, "a.txt").unwrap();
    assert_eq!(detail.ours.as_deref(), Some("1\nM\n3\n4\n5\nM6\n7\n"));
    for f in ["a.txt", "b.txt"] {
        resolve(
            p,
            &ResolveRequest {
                path: f.into(),
                side: Some("theirs".into()),
                ..Default::default()
            },
        )
        .unwrap();
    }
    let done = continue_operation(p).unwrap();
    assert_eq!(done.outcome, "done", "{}", done.message);
    assert_eq!(
        fs::read_to_string(p.join("a.txt")).unwrap(),
        "1\nF\n3\n4\n5\nF6\n7\n"
    );
    assert_eq!(
        sh(p, &["log", "--format=%s", "-3"])
            .lines()
            .collect::<Vec<_>>(),
        ["feature", "main", "base"]
    );
}

#[test]
fn rerere_replays_a_known_resolution() {
    let d = repo();
    let p = d.path();
    let before = sh(p, &["rev-parse", "HEAD"]);
    start_operation(p, "merge", "feature").unwrap();
    resolve(
        p,
        &ResolveRequest {
            path: "a.txt".into(),
            content: Some("settled\n".into()),
            ..Default::default()
        },
    )
    .unwrap();
    resolve(
        p,
        &ResolveRequest {
            path: "b.txt".into(),
            side: Some("ours".into()),
            ..Default::default()
        },
    )
    .unwrap();
    continue_operation(p).unwrap();
    sh(p, &["reset", "-q", "--hard", before.trim()]);
    // Même merge : rerere rejoue a.txt ; seul b.txt (suppression) reste à trancher.
    let r = start_operation(p, "merge", "feature").unwrap();
    let a = r.state.files.iter().find(|f| f.path == "a.txt");
    assert!(a.is_none_or(|f| f.resolved), "{:?}", r.state.files);
    assert_eq!(fs::read_to_string(p.join("a.txt")).unwrap(), "settled\n");
}

#[test]
fn binary_and_path_guards() {
    let d = tempfile::tempdir().unwrap();
    let p = d.path();
    init(p);
    fs::write(p.join("x.bin"), [0u8, 1, 2]).unwrap();
    sh(p, &["add", "."]);
    sh(
        p,
        &[
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@e",
            "commit",
            "-qm",
            "b",
        ],
    );
    sh(p, &["checkout", "-qb", "o"]);
    fs::write(p.join("x.bin"), [0u8, 9, 9]).unwrap();
    sh(
        p,
        &[
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@e",
            "commit",
            "-qam",
            "o",
        ],
    );
    sh(p, &["checkout", "-q", "main"]);
    fs::write(p.join("x.bin"), [0u8, 7, 7]).unwrap();
    sh(
        p,
        &[
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@e",
            "commit",
            "-qam",
            "m",
        ],
    );
    // The merge stops on the conflict before any commit. Git still wants an identity to
    // start it, and a CI runner has no global one: the repository gets its own.
    sh(p, &["config", "user.name", "t"]);
    sh(p, &["config", "user.email", "t@e"]);
    let r = start_operation(p, "merge", "o").unwrap();
    assert_eq!(r.outcome, "conflicts");
    let detail = conflict_file(p, "x.bin").unwrap();
    assert!(detail.binary && detail.segments.is_empty() && detail.ours.is_none());
    let e = resolve(
        p,
        &ResolveRequest {
            path: "x.bin".into(),
            choices: Some(vec![]),
            ..Default::default()
        },
    )
    .unwrap_err();
    assert!(e.to_string().contains("binary"));
    resolve(
        p,
        &ResolveRequest {
            path: "x.bin".into(),
            side: Some("theirs".into()),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(fs::read(p.join("x.bin")).unwrap(), [0u8, 9, 9]);
    assert!(matches!(
        conflict_file(p, "../etc/passwd"),
        Err(GitError::PathEscape(_))
    ));
    assert!(start_operation(p, "merge", "--help").is_err());
    let _ = conflicts::marker_line("");
}

#[test]
fn pull_summary_reports_pulled_then_synchronized() {
    let up = tempfile::tempdir().unwrap();
    let u = up.path();
    init(u);
    fs::write(u.join("f"), "1\n").unwrap();
    sh(u, &["add", "."]);
    sh(u, &["commit", "-qm", "one"]);
    let clone = tempfile::tempdir().unwrap();
    let c = clone.path().join("c");
    sh(clone.path(), &["clone", "-q", u.to_str().unwrap(), "c"]);
    fs::write(u.join("f"), "2\n").unwrap();
    sh(u, &["commit", "-qam", "two"]);
    let git = fondation_git::GitService::default();
    let s = git.pull_summary(&c).unwrap();
    assert_eq!(
        (
            s.status.as_str(),
            s.ref_name.as_str(),
            s.upstream_ref.as_deref()
        ),
        ("pulled", "main", Some("origin/main"))
    );
    let s = git.pull_summary(&c).unwrap();
    assert_eq!(s.status, "up_to_date");
}
