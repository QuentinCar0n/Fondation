use super::watch::{Snapshot, changes, message, parse_snapshot};
use super::*;

#[test]
fn handles_every_pr_tool() {
    for t in [
        "pull_request_update",
        "pull_request_respond",
        "link_pull_requests",
        "unlink_pull_requests",
        "watch_pull_request",
        "unwatch_pull_request",
        "ci_rerun",
        "read_pull_request_guide",
        "write_pull_request_guides",
    ] {
        assert!(handles(t), "{t}");
    }
    assert!(!handles("pull_request_read"));
}

#[test]
fn pr_ref_reads_number_string_and_url() {
    assert_eq!(
        pr_ref(&json!({ "number": 42 })).unwrap(),
        PrRef {
            number: 42,
            repo: None
        }
    );
    assert_eq!(pr_ref(&json!({ "pr_number": "#7" })).unwrap().number, 7);
    let r = pr_ref(&json!({ "pr_url": "https://github.com/acme/app/pull/12/files" })).unwrap();
    assert_eq!(r.number, 12);
    assert_eq!(r.repo.unwrap().gh_repo(), "acme/app");
    let r = pr_ref(&json!({ "url": "https://ghe.corp/acme/app/pull/3" })).unwrap();
    assert_eq!(r.repo.unwrap().gh_repo(), "ghe.corp/acme/app");
    assert!(pr_ref(&json!({})).is_err());
    assert!(pr_ref(&json!({ "number": 0 })).is_err());
    assert!(pr_ref(&json!({ "url": "https://github.com/acme/app/issues/3" })).is_err());
    assert!(pr_ref(&json!({ "url": "https://github.com/acme/app/pull/3", "number": 4 })).is_err());
}

#[test]
fn update_builds_gh_commands_in_order() {
    let pr = PrRef {
        number: 5,
        repo: None,
    };
    let c = update_commands(&pr, Some(" New title "), Some("Body"), Some(false)).unwrap();
    assert_eq!(c[0].0, "title");
    assert_eq!(c[0].1, ["pr", "edit", "5", "--title=New title"]);
    assert_eq!(c[1].1, ["pr", "edit", "5", "--body=Body"]);
    assert_eq!(c[2].1, ["pr", "ready", "5"]);
    let c = update_commands(&pr, None, None, Some(true)).unwrap();
    assert_eq!(c[0].1, ["pr", "ready", "5", "--undo"]);
    assert!(update_commands(&pr, None, None, None).is_err());
    assert!(update_commands(&pr, Some("  "), None, None).is_err());
    let url = pr_ref(&json!({ "url": "https://github.com/o/r/pull/5" })).unwrap();
    let c = update_commands(&url, Some("T"), None, None).unwrap();
    assert_eq!(c[0].1.last().unwrap(), "--repo=o/r");
}

#[test]
fn reply_target_and_args() {
    assert_eq!(
        reply_target(&json!({ "thread_id": "thr_1" })).unwrap(),
        ReplyTarget::Conversation
    );
    assert_eq!(
        reply_target(&json!({ "thread_id": "PRRT_kwDOabc" })).unwrap(),
        ReplyTarget::ReviewThread("PRRT_kwDOabc".into())
    );
    assert_eq!(
        reply_target(&json!({ "in_reply_to": "991" })).unwrap(),
        ReplyTarget::ReviewComment(991)
    );
    assert!(reply_target(&json!({ "comment_id": "abc" })).is_err());
    assert!(reply_target(&json!({ "review_thread_id": "bad id!" })).is_err());

    let pr = pr_ref(&json!({ "url": "https://github.com/o/r/pull/9" })).unwrap();
    let a = reply_args(&ReplyTarget::ReviewComment(77), Some(&pr), "ok").unwrap();
    assert_eq!(
        a,
        [
            "api",
            "-X",
            "POST",
            "repos/o/r/pulls/9/comments/77/replies",
            "-f",
            "body=ok"
        ]
    );
    let a = reply_args(&ReplyTarget::Conversation, Some(&pr), "hi").unwrap();
    assert_eq!(a, ["pr", "comment", "9", "--body=hi", "--repo=o/r"]);
    let a = reply_args(&ReplyTarget::ReviewThread("PRRT_1".into()), None, "x").unwrap();
    assert!(a.contains(&"id=PRRT_1".to_string()));
    assert!(reply_args(&ReplyTarget::Conversation, None, "x").is_err());
}

#[test]
fn api_paths_get_host_off_github() {
    let pr = pr_ref(&json!({ "url": "https://ghe.corp/o/r/pull/1" })).unwrap();
    let a = api_with_repo(
        vec!["api".into(), "repos/{owner}/{repo}/x".into()],
        pr.repo.as_ref(),
    );
    assert_eq!(a, ["api", "--hostname=ghe.corp", "repos/o/r/x"]);
}

#[test]
fn url_list_merges_shapes_and_drops_repeats() {
    let v = json!({
        "urls": [" https://github.com/o/r/pull/1 ", { "url": "https://github.com/o/r/pull/2" }, "", 3],
        "pr_urls": ["https://github.com/o/r/pull/1"],
        "url": "https://github.com/o/r/pull/4",
    });
    assert_eq!(
        url_list(&v),
        [
            "https://github.com/o/r/pull/1",
            "https://github.com/o/r/pull/2",
            "https://github.com/o/r/pull/4"
        ]
    );
    assert!(url_list(&json!({})).is_empty());
    assert_eq!(link_thread(&json!({})), "default");
    assert_eq!(link_thread(&json!({ "thread_id": "t1" })), "t1");
}

#[test]
fn failed_runs_of_the_latest_commit_one_per_workflow() {
    let runs = json!([
        { "databaseId": 9, "workflowName": "CI", "conclusion": "failure", "headSha": "b" },
        { "databaseId": 8, "workflowName": "Lint", "conclusion": "success", "headSha": "b" },
        { "databaseId": 7, "workflowName": "CI", "conclusion": "failure", "headSha": "b" },
        { "databaseId": 6, "workflowName": "Deploy", "conclusion": "cancelled", "headSha": "b" },
        { "databaseId": 5, "workflowName": "Docs", "conclusion": "failure", "headSha": "a" },
        { "databaseId": 4, "workflowName": "Pending", "conclusion": "", "status": "in_progress", "headSha": "b" },
    ]);
    assert_eq!(
        pick_failed_runs(&runs, None),
        [(9, "CI".to_string()), (6, "Deploy".to_string())]
    );
    assert_eq!(
        pick_failed_runs(&runs, Some("a")),
        [(5, "Docs".to_string())]
    );
    assert!(pick_failed_runs(&json!([]), None).is_empty());
    // A newer successful run of a workflow hides its older failure.
    let rerun_passed = json!([
        { "databaseId": 2, "workflowName": "CI", "conclusion": "success", "headSha": "c" },
        { "databaseId": 1, "workflowName": "CI", "conclusion": "failure", "headSha": "c" },
    ]);
    assert!(pick_failed_runs(&rerun_passed, None).is_empty());
}

#[test]
fn run_id_accepts_numbers_and_digit_strings() {
    assert_eq!(run_id_arg(&json!({ "run_id": 12 })).unwrap(), Some(12));
    assert_eq!(run_id_arg(&json!({ "run_id": "34" })).unwrap(), Some(34));
    assert_eq!(run_id_arg(&json!({})).unwrap(), None);
    assert!(run_id_arg(&json!({ "run_id": "abc" })).is_err());
}

#[test]
fn guide_inputs_validate_stops() {
    let stop = json!({ "title": " Start here ", "summary": "s", "questions": [" q ", ""] });
    let one = guide_inputs(&json!({ "number": 3, "stops": [stop], "head_sha": "abc" })).unwrap();
    assert_eq!(one.len(), 1);
    assert_eq!(one[0].number, 3);
    assert_eq!(one[0].head_sha.as_deref(), Some("abc"));
    assert_eq!(one[0].stops[0].title, "Start here");
    assert_eq!(one[0].stops[0].questions, ["q"]);
    let many = guide_inputs(&json!({ "guides": [
        { "url": "https://github.com/o/r/pull/1", "stops": [{ "title": "A" }] },
        { "number": 2, "guide": { "stops": [{ "title": "B" }] } },
    ]}))
    .unwrap();
    assert_eq!(many.iter().map(|g| g.number).collect::<Vec<_>>(), [1, 2]);
    assert!(guide_inputs(&json!({ "number": 3 })).is_err());
    assert!(guide_inputs(&json!({ "number": 3, "stops": [{ "title": " " }] })).is_err());
    assert!(guide_inputs(&json!({ "guides": [] })).is_err());
}

#[test]
fn snapshot_reads_checks_and_reviews() {
    let v = json!({
        "state": "OPEN",
        "reviewDecision": "REVIEW_REQUIRED",
        "statusCheckRollup": [
            { "__typename": "CheckRun", "name": "build", "status": "COMPLETED", "conclusion": "SUCCESS" },
            { "__typename": "CheckRun", "name": "test", "status": "COMPLETED", "conclusion": "FAILURE" },
            { "__typename": "StatusContext", "context": "ci/legacy", "state": "ERROR" },
        ],
        "latestReviews": [
            { "author": { "login": "ana" }, "state": "COMMENTED", "submittedAt": "t1" }
        ],
    });
    let s = parse_snapshot(&v);
    assert_eq!(s.ci, "failing");
    assert_eq!(s.failed_checks, ["ci/legacy", "test"]);
    assert_eq!(s.reviews, ["ana:COMMENTED:t1"]);
    assert_eq!(s.review_decision.as_deref(), Some("REVIEW_REQUIRED"));

    let pending = json!({ "state": "OPEN", "statusCheckRollup": [
        { "name": "test", "status": "IN_PROGRESS", "conclusion": "" },
        { "name": "x", "status": "COMPLETED", "conclusion": "FAILURE" },
    ]});
    let p = parse_snapshot(&pending);
    assert_eq!(p.ci, "pending");
    assert!(p.failed_checks.is_empty());
    assert_eq!(parse_snapshot(&json!({ "state": "OPEN" })).ci, "none");
}

#[test]
fn changes_report_ends_of_ci_reviews_and_state() {
    let base = Snapshot {
        state: "OPEN".into(),
        review_decision: None,
        ci: "pending".into(),
        failed_checks: vec![],
        reviews: vec![],
    };
    // A run still in progress says nothing.
    assert!(changes(&base, &base).is_empty());

    let failed = Snapshot {
        ci: "failing".into(),
        failed_checks: vec!["test".into()],
        ..base.clone()
    };
    assert_eq!(changes(&base, &failed), ["CI failed: test."]);
    assert!(changes(&failed, &failed).is_empty());

    let reviewed = Snapshot {
        ci: "passing".into(),
        review_decision: Some("CHANGES_REQUESTED".into()),
        reviews: vec!["bo:CHANGES_REQUESTED:t2".into()],
        ..base.clone()
    };
    assert_eq!(
        changes(&failed, &reviewed),
        [
            "CI passed.",
            "Review decision: changes requested.",
            "New review from bo: changes requested."
        ]
    );
    let merged = Snapshot {
        state: "MERGED".into(),
        ..reviewed.clone()
    };
    assert_eq!(
        changes(&reviewed, &merged),
        ["The pull request is now merged."]
    );

    let m = message("https://github.com/o/r/pull/1", &["CI passed.".into()]);
    assert!(m.starts_with("Watched pull request https://github.com/o/r/pull/1 changed:"));
    assert!(m.contains("- CI passed.\n"));
}
