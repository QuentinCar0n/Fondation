use super::*;
use crate::logic::threads::sidebar::thread_list;
use serde_json::json;

const NOW: i64 = 1_000_000_000;
const MIN: i64 = 60_000;

fn thread(id: &str, project: &str, status: &str, minutes_ago: i64) -> ThreadView {
    ThreadView {
        id: id.into(),
        project_id: Some(project.into()),
        title: format!("Thread {id}"),
        status: status.into(),
        updated_at_ms: NOW - minutes_ago * MIN,
        ..Default::default()
    }
}

fn project(id: &str, name: &str) -> ProjectView {
    ProjectView {
        id: id.into(),
        name: name.into(),
        root_path: format!("/src/{id}"),
        ..Default::default()
    }
}

fn input(threads: Vec<ThreadView>) -> ChatListInput {
    ChatListInput {
        threads,
        settled: vec![],
        archived: vec![],
        projects: vec![
            project("p1", "Atlas"),
            project("p2", "Kernel"),
            project(NO_PROJECT_ID, "No project"),
        ],
        settled_count: 0,
        phase: ConnectionPhase::Connected,
        grouping: ProjectGrouping::Repository,
        repositories: vec![],
        by_project: true,
        working_section: true,
        project_filter: None,
        query: String::new(),
        message_hits: vec![],
        goals: vec![],
        bot_threads: vec![],
        pull_requests: vec![],
        linked_pull_requests: HashMap::new(),
        now_ms: NOW,
    }
}

fn ids(rows: &[ChatRow]) -> Vec<&str> {
    rows.iter().map(|r| r.id.as_str()).collect()
}

fn organized(list: &ChatList) -> (&[ChatRow], &[ChatRow], &[ChatProject]) {
    match &list.sections {
        ChatSections::Organized {
            pinned,
            chats,
            projects,
        } => (pinned, chats, projects),
        other => panic!("{other:?}"),
    }
}

fn status(t: ThreadView) -> Option<ChatStatus> {
    status_of(&t, ConnectionPhase::Connected, false, NOW)
}

#[test]
fn one_status_per_row_and_the_user_first() {
    let t = |s: &str| thread("t", "p1", s, 1);
    assert_eq!(status(t("idle")), None);
    assert_eq!(status(t("starting")), Some(ChatStatus::SettingUp));
    for s in ["running", "compacting", "awaiting_checkpoint"] {
        assert_eq!(status(t(s)), Some(ChatStatus::Working), "{s}");
    }
    assert_eq!(status(t("awaiting_input")), Some(ChatStatus::NeedsYou));
    let waits = ThreadView {
        pending_approvals: 1,
        ..t("running")
    };
    assert_eq!(status(waits.clone()), Some(ChatStatus::NeedsYou));
    assert_eq!(status(t("paused_usage_limit")), Some(ChatStatus::Limited));
    assert_eq!(status(t("failed")), Some(ChatStatus::Failed));
    assert_eq!(status(t("completed")), None, "seen");
    assert_eq!(
        status(ThreadView {
            unread: true,
            ..t("completed")
        }),
        Some(ChatStatus::Done)
    );
    assert_eq!(
        status(ThreadView {
            snoozed_until_ms: Some(NOW),
            ..t("idle")
        }),
        Some(ChatStatus::Woke)
    );
    assert_eq!(
        status_of(&t("running"), ConnectionPhase::Connected, true, NOW),
        Some(ChatStatus::Goal)
    );
    // Without the machine, what it was doing is not known any more.
    assert_eq!(
        status_of(&waits, ConnectionPhase::Unavailable, false, NOW),
        Some(ChatStatus::Offline)
    );
    assert_eq!(
        status_of(&t("failed"), ConnectionPhase::Unavailable, false, NOW),
        Some(ChatStatus::Failed)
    );
}

#[test]
fn sections_follow_the_shared_order() {
    let mut pin = thread("pin", "p1", "running", 9);
    pin.pinned = true;
    let mut side = thread("side", "p1", "idle", 0);
    side.is_side_chat = true;
    let mut snoozed = thread("zz", "p1", "idle", 1);
    snoozed.snoozed_until_ms = Some(NOW + 120 * MIN);
    let list = chat_list(input(vec![
        pin,
        side,
        snoozed,
        thread("old", "p1", "idle", 50),
        thread("new", "p1", "running", 5),
        thread("k", "p2", "failed", 2),
        thread("free", NO_PROJECT_ID, "idle", 3),
        thread("lost", "gone", "idle", 4),
        thread("bot", "prj_bot_1", "idle", 0),
    ]));
    let (pinned, chats, projects) = organized(&list);
    assert_eq!(ids(pinned), ["pin"]);
    assert_eq!(ids(chats), ["free", "lost"]);
    let names: Vec<_> = projects
        .iter()
        .map(|p| (p.name.as_str(), ids(&p.rows), p.attention))
        .collect();
    assert_eq!(
        names,
        [
            // Its side chat moved last: it counts for the order, not for the rows.
            ("Atlas", vec!["new", "old"], Some(ChatAttention::Working)),
            ("Kernel", vec!["k"], Some(ChatAttention::Failed)),
        ]
    );
    assert_eq!(projects[0].last_activity, "5m");
    assert_eq!(ids(&list.snoozed), ["zz"]);
    assert_eq!(
        (list.snoozed[0].time.as_str(), list.snoozed[0].status),
        ("2h", None)
    );
    assert_eq!(
        list.projects
            .iter()
            .map(|p| p.id.as_str())
            .collect::<Vec<_>>(),
        ["p1", "p2"]
    );
    assert!(!list.selectable_ids.contains(&"bot".into()) && list.selectable_ids.len() == 7);
}

#[test]
fn projects_of_one_repository_are_one_section() {
    let mut i = input(vec![
        thread("a", "p1", "idle", 1),
        thread("b", "p2", "idle", 2),
        thread("c", "p1", "idle", 3),
    ]);
    let repo = |p: &str| ProjectRepository {
        project_id: p.into(),
        repo_root: Some(format!("/src/{p}")),
        remote_url: Some("git@github.com:o/mono.git".into()),
    };
    i.repositories = vec![repo("p1"), repo("p2")];
    let list = chat_list(i.clone());
    let (_, _, projects) = organized(&list);
    assert_eq!(projects.len(), 1);
    assert_eq!(
        (projects[0].name.as_str(), ids(&projects[0].rows)),
        ("mono", vec!["a", "b", "c"])
    );
    // The filter of one project takes its whole group.
    i.project_filter = Some("p2".into());
    let ChatSections::Project { project } = chat_list(i.clone()).sections else {
        panic!()
    };
    assert_eq!(ids(&project.rows), ["a", "b", "c"]);
    i.grouping = ProjectGrouping::Separate;
    let ChatSections::Project { project } = chat_list(i).sections else {
        panic!()
    };
    assert_eq!(
        (project.name.as_str(), ids(&project.rows)),
        ("Kernel", vec!["b"])
    );
}

#[test]
fn a_search_reads_titles_branches_messages_and_the_archive() {
    let mut on_branch = thread("b", "p1", "idle", 2);
    on_branch.branch = Some("fix/LOGIN".into());
    let mut titled = thread("t", "p2", "idle", 1);
    titled.title = "Login page".into();
    let mut i = input(vec![
        on_branch,
        titled,
        thread("hit", "p1", "idle", 3),
        thread("no", "p1", "idle", 4),
    ]);
    let mut kept = thread("arch", "p1", "idle", 9);
    kept.title = "Old login".into();
    i.settled = vec![kept.clone()];
    i.archived = vec![kept];
    i.settled_count = 8;
    i.message_hits = vec!["hit".into()];
    assert_eq!(chat_list(i.clone()).settled_count, 8);
    assert!(chat_list(i.clone()).archived.is_empty());
    i.query = "  login ".into();
    let list = chat_list(i.clone());
    let ChatSections::Results { rows } = &list.sections else {
        panic!()
    };
    assert_eq!(ids(rows), ["t", "b", "hit"]);
    assert_eq!(rows[0].project_name.as_deref(), Some("Kernel"));
    assert_eq!(list.archived[0].thread_id, "arch");
    assert!(
        list.settled.is_empty(),
        "an archived thread is not settled twice"
    );
    assert_eq!(list.settled_count, 0);
    i.query = "nothing like it".into();
    i.message_hits.clear();
    assert!(chat_list(i).is_empty);
}

#[test]
fn the_flat_list_keeps_groups_together() {
    let in_group = |id: &str, m: i64, g: &str| ThreadView {
        group_name: Some(g.into()),
        ..thread(id, "p1", "idle", m)
    };
    let mut i = input(vec![
        in_group("a", 1, " Release "),
        thread("b", "p1", "idle", 2),
        in_group("c", 3, "Release"),
        in_group("d", 4, "subagents"),
        thread("w", "p1", "running", 0),
    ]);
    i.by_project = false;
    let list = chat_list(i.clone());
    let ChatSections::Flat { entries, working } = &list.sections else {
        panic!()
    };
    let shown: Vec<_> = entries
        .iter()
        .map(|e| (e.group.as_deref(), ids(&e.rows)))
        .collect();
    assert_eq!(
        shown,
        [
            (Some("Release"), vec!["a", "c"]),
            (None, vec!["b"]),
            (None, vec!["d"])
        ]
    );
    assert_eq!(ids(working), ["w"]);
    assert_eq!(list.group_names, ["Release"]);
    i.working_section = false;
    let ChatSections::Flat { entries, working } = chat_list(i).sections else {
        panic!()
    };
    assert!(working.is_empty());
    assert_eq!(entries[0].rows[0].id, "w");
}

#[test]
fn rows_name_their_pull_request_and_their_error() {
    let mut branch = thread("b", "p1", "failed", 2);
    branch.branch = Some("feat".into());
    branch.run_error_message = Some(r#"{"error":{"message":"Quota reached"}}"#.into());
    let mut main = thread("m", "p1", "idle", 3);
    main.branch = Some("main".into());
    let mut i = input(vec![branch, main]);
    let pr = |number, head: &str, state: &str| ListedPullRequest {
        number,
        head_ref: head.into(),
        state: state.into(),
    };
    i.pull_requests = vec![pr(4, "feat", "merged"), pr(5, "main", "open")];
    i.linked_pull_requests = HashMap::from([("m".into(), 9)]);
    let list = chat_list(i);
    let rows = &organized(&list).2[0].rows;
    assert_eq!(
        rows[0].pull_request,
        Some(ChatPullRequest {
            number: 4,
            state: Some("merged".into())
        })
    );
    assert_eq!(rows[0].error.as_deref(), Some("Quota reached"));
    assert_eq!(
        rows[1].pull_request,
        Some(ChatPullRequest {
            number: 9,
            state: None
        })
    );
}

#[test]
fn a_list_with_an_unknown_thread_keeps_the_others() {
    assert!(thread_list("not json".into()).is_empty());
    // As a real fondationd writes one.
    let good = json!({"archived_at_ms": 7, "branch": "master", "diff_added": 0, "diff_removed": 0, "group_name": null,
        "id": "t1", "interaction_mode": "default", "is_side_chat": false, "last_seq": 22, "link_origin": null,
        "model_id": null, "parent_thread_id": null, "pending_approvals": 0, "pinned": false, "project_id": "p1",
        "provider_instance_id": "claude-default", "provider_session_id": null, "queued_turns": 0,
        "run_state": {"kind": "idle"}, "runtime_mode": "auto", "settled_at_ms": 6, "snoozed_until_ms": null,
        "title": "Chat 1", "updated_at_ms": 7, "worktree_path": null});
    let list = json!([{"id": "x"}, good]);
    for body in [
        list.clone(),
        json!({"thread_ids": ["x", "t1"], "threads": list}),
    ] {
        let threads = thread_list(body.to_string());
        assert_eq!(threads.len(), 1, "{body}");
        assert_eq!(
            (threads[0].title.as_str(), threads[0].archived_at_ms),
            ("Chat 1", Some(7))
        );
    }
}
