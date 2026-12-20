//! Bot rules tests, moved with the guards from `fondation-orchestrator`. Assertions unchanged:
//! `decide` here is the client dispatch (both guards, then the orchestrator), and
//! `decide_for_bot_runtime` the bots runtime's own dispatch (home-thread guard only).

use super::*;
use fondation_orchestrator::{
    DAY_MS, DEFAULT_AUTO_SETTLE_AFTER_DAYS, Decision, default_project, note_thread_run,
    thread_is_working,
};
use fondation_protocol::{
    DomainEvent, InteractionMode, OrchestrationCommand, Project, RuntimeMode, TurnItemKind,
};

/// Client dispatch: the guards in their hook order, then the orchestrator.
fn decide(
    s: &OrchestratorState,
    cmd: OrchestrationCommand,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    guard_bot_project_reserved(s, &cmd)?;
    decide_for_bot_runtime(s, cmd, now_ms)
}

/// The bots runtime's dispatch: the project reservation does not apply to it.
fn decide_for_bot_runtime(
    s: &OrchestratorState,
    cmd: OrchestrationCommand,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    guard_bot_home_thread(s, &cmd)?;
    fondation_orchestrator::decide(s, cmd, now_ms)
}

/// The hooks give the same refusal strings as the typed guards, and skip the reservation for
/// the bots runtime.
#[test]
fn hooks_deny_with_the_wire_strings() {
    let mut hooks = Hooks::default();
    install(&mut hooks);
    let s = home_state();
    let create = OrchestrationCommand::CreateProject {
        project_id: "prj_bot_b".into(),
        name: "B".into(),
        root_path: "/tmp/bots/b".into(),
    };
    assert_eq!(
        hooks.guard(&s, &create),
        GuardDecision::Deny(OrchestratorError::BotProjectReserved.to_string())
    );
    assert_eq!(hooks.guard_as(&s, &create, true), GuardDecision::Allow);
    let settle = OrchestrationCommand::SettleThread {
        thread_id: "home".into(),
        settled: true,
    };
    for internal in [false, true] {
        assert_eq!(
            hooks.guard_as(&s, &settle, internal),
            GuardDecision::Deny(OrchestratorError::BotHomeThread.to_string())
        );
    }
}

fn apply(state: &mut OrchestratorState, d: &Decision) {
    for ev in &d.events {
        match ev {
            DomainEvent::ProjectUpserted(p) => {
                state.projects.insert(p.id.clone(), p.clone());
            }
            DomainEvent::ProjectDeleted { project_id } => {
                state.projects.remove(project_id);
            }
            DomainEvent::ThreadUpserted(t) => {
                // As the store does: every run the thread starts is recorded.
                note_thread_run(&mut state.thread_runs, t);
                state.threads.insert(t.id.clone(), t.clone());
            }
            DomainEvent::ThreadDeleted { thread_id } => {
                state.threads.remove(thread_id);
            }
            DomainEvent::TurnItemUpserted(i) => {
                let e = state.next_ordinal.entry(i.thread_id.clone()).or_insert(1);
                if i.ordinal >= *e {
                    *e = i.ordinal + 1;
                }
                match &i.kind {
                    // Like `FondationStore::load_orchestrator_state`: open cards only.
                    TurnItemKind::ApprovalRequest {
                        request_id,
                        decision: None,
                        ..
                    }
                    | TurnItemKind::UserInputRequest {
                        request_id,
                        answer: None,
                        ..
                    }
                    | TurnItemKind::SecretRequest {
                        request_id,
                        answered: false,
                        ..
                    }
                    | TurnItemKind::FeedbackRequest {
                        request_id,
                        response: None,
                        ..
                    } => {
                        state.open_requests.insert(request_id.clone(), i.clone());
                    }
                    TurnItemKind::ApprovalRequest { request_id, .. }
                    | TurnItemKind::UserInputRequest { request_id, .. }
                    | TurnItemKind::SecretRequest { request_id, .. }
                    | TurnItemKind::FeedbackRequest { request_id, .. } => {
                        state.open_requests.remove(request_id);
                    }
                    TurnItemKind::ProposedPlan { .. } => {
                        state.plan_items.insert(i.id.clone(), i.clone());
                    }
                    TurnItemKind::Checkpoint { checkpoint_id, .. } => {
                        state
                            .last_checkpoint_id
                            .insert(i.thread_id.clone(), checkpoint_id.clone());
                    }
                    _ => {}
                }
            }
            DomainEvent::TurnQueued {
                thread_id,
                queued,
                front,
            } => {
                let q = state.queued_turns.entry(thread_id.clone()).or_default();
                if *front {
                    q.insert(0, queued.clone());
                } else {
                    q.push(queued.clone());
                }
            }
            _ => {}
        }
    }
}

fn base_state() -> OrchestratorState {
    let mut s = OrchestratorState::default();
    let d = decide(
        &s,
        OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "Fondation Ultra".into(),
            root_path: "/tmp/fu".into(),
        },
        1000,
    )
    .unwrap();
    apply(&mut s, &d);
    let d2 = decide(
        &s,
        OrchestrationCommand::CreateThread {
            thread_id: "t1".into(),
            project_id: "p1".into(),
            title: "Build core".into(),
            provider_instance_id: "claude-default".into(),
            model_id: Some("claude-sonnet-4-6".into()),
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
        1001,
    )
    .unwrap();
    apply(&mut s, &d2);
    s
}

fn auto_settle(
    s: &OrchestratorState,
    tid: &str,
    after_ms: i64,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    let snapshot_updated_at_ms = s.threads[tid].updated_at_ms;
    decide(
        s,
        OrchestrationCommand::AutoSettleThread {
            thread_id: tid.into(),
            snapshot_at_ms: now_ms,
            snapshot_updated_at_ms,
            after_ms,
            merged_at_ms: None,
        },
        now_ms,
    )
}

/// A bot's home thread is never settled, however long the bot stays idle: deleting the bot
/// is the only path that archives it. It is recognized by its `bot:` link only: a fork in
/// `prj_bot_` is an ordinary thread.
#[test]
fn auto_settle_never_settles_a_bot_home_thread() {
    let s = base_state();
    let updated = s.threads["t1"].updated_at_ms;
    let eight_days = updated + 8 * DAY_MS;
    let after = DEFAULT_AUTO_SETTLE_AFTER_DAYS * DAY_MS;
    assert!(
        auto_settle(&s, "t1", after, eight_days).is_ok(),
        "plain thread settles"
    );
    let home = |link: Option<&str>, project: &str| {
        let mut s = s.clone();
        let t = s.threads.get_mut("t1").unwrap();
        t.link_origin = link.map(str::to_string);
        t.project_id = project.into();
        s
    };
    let fork = home(Some("fork"), "prj_bot_a");
    assert!(!is_bot_home_thread(&fork.threads["t1"]));
    assert!(
        auto_settle(&fork, "t1", after, eight_days).is_ok(),
        "fork settles"
    );
    for state in [
        home(Some("bot:bot_a"), "prj_bot_a"),
        home(Some("bot:bot_a"), "prj_other"),
    ] {
        assert!(is_bot_home_thread(&state.threads["t1"]));
        assert_eq!(
            auto_settle(&state, "t1", after, eight_days),
            Err(OrchestratorError::AutoSettleRejected("bot home thread"))
        );
    }
}

/// Every caller (`/api/dispatch`, MCP `fondation_thread_organize`, the CLI) goes through `decide`:
/// settle and archive of a bot's home thread are refused there. Unsettle and unarchive stay
/// open, and bot deletion archives through `ArchiveBotHomeThread`.
#[test]
fn settle_and_archive_refuse_a_bot_home_thread() {
    let mut s = base_state();
    let t = s.threads.get_mut("t1").unwrap();
    t.link_origin = Some("bot:bot_a".into());
    t.project_id = "prj_bot_a".into();
    let settle = |settled| OrchestrationCommand::SettleThread {
        thread_id: "t1".into(),
        settled,
    };
    let archive = |archived| OrchestrationCommand::ArchiveThread {
        thread_id: "t1".into(),
        archived,
    };
    let refused = Some(OrchestratorError::BotHomeThread);
    assert_eq!(decide(&s, settle(true), 2000).err(), refused);
    assert_eq!(decide(&s, archive(true), 2000).err(), refused);
    assert_eq!(
        OrchestratorError::BotHomeThread.to_string(),
        "A bot's home thread cannot be settled or archived. Delete the bot instead."
    );

    // A home thread settled before the guard: unsettle still works.
    let mut t = s.threads["t1"].clone();
    t.settled_at_ms = Some(1500);
    s.threads.insert("t1".into(), t);
    let d = decide(&s, settle(false), 2100).unwrap();
    apply(&mut s, &d);
    assert_eq!(s.threads["t1"].settled_at_ms, None);

    let d = decide(
        &s,
        OrchestrationCommand::ArchiveBotHomeThread {
            thread_id: "t1".into(),
        },
        3000,
    )
    .unwrap();
    apply(&mut s, &d);
    assert_eq!(s.threads["t1"].archived_at_ms, Some(3000));
    // Its bot is gone: unarchive is refused (R4-m1).
    assert_eq!(
        decide(&s, archive(false), 4000).err(),
        Some(OrchestratorError::DeletedBotHomeThread)
    );
}

/// `base_state` plus a bot project `prj_bot_a` and its home thread `home`.
fn home_state() -> OrchestratorState {
    let mut s = base_state();
    for cmd in [
        OrchestrationCommand::CreateProject {
            project_id: "prj_bot_a".into(),
            name: "Scout".into(),
            root_path: "/tmp/bots/a/work".into(),
        },
        OrchestrationCommand::CreateThread {
            thread_id: "home".into(),
            project_id: "prj_bot_a".into(),
            title: "Scout".into(),
            provider_instance_id: "claude-default".into(),
            model_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: Some("bot:bot_a".into()),
            is_side_chat: false,
        },
    ] {
        let d = decide_for_bot_runtime(&s, cmd, 1500).unwrap();
        apply(&mut s, &d);
    }
    s
}

/// "Move to project…": `UpdateThread` with only `project_id`.
fn move_thread(thread_id: &str, project_id: &str) -> OrchestrationCommand {
    OrchestrationCommand::UpdateThread {
        thread_id: thread_id.into(),
        title: None,
        provider_instance_id: None,
        model_id: None,
        runtime_mode: None,
        interaction_mode: None,
        pinned: None,
        group_name: None,
        project_id: Some(project_id.into()),
    }
}

fn archive_home(s: &mut OrchestratorState) {
    let cmd = OrchestrationCommand::ArchiveBotHomeThread {
        thread_id: "home".into(),
    };
    let d = decide(s, cmd, 2500).unwrap();
    apply(s, &d);
}

fn fork_home(s: &mut OrchestratorState, new_id: &str) {
    let cmd = OrchestrationCommand::ForkThread {
        new_thread_id: new_id.into(),
        source_thread_id: "home".into(),
        up_to_ordinal: None,
        title: None,
    };
    let d = decide(s, cmd, 1600).unwrap();
    apply(s, &d);
}

#[test]
fn a_fork_in_a_bot_project_can_be_archived_and_deleted() {
    let mut s = home_state();
    fork_home(&mut s, "f1");
    assert_eq!(s.threads["f1"].project_id, "prj_bot_a");
    assert!(!is_bot_home_thread(&s.threads["f1"]));
    let archive = OrchestrationCommand::ArchiveThread {
        thread_id: "f1".into(),
        archived: true,
    };
    let d = decide(&s, archive, 2000).unwrap();
    apply(&mut s, &d);
    assert_eq!(s.threads["f1"].archived_at_ms, Some(2000));
    let delete = OrchestrationCommand::DeleteThread {
        thread_id: "f1".into(),
    };
    assert!(decide(&s, delete, 2100).is_ok());
}

#[test]
fn a_move_into_a_bot_project_is_refused() {
    let mut s = home_state();
    fork_home(&mut s, "f1");
    assert_eq!(
        decide(&s, move_thread("t1", "prj_bot_a"), 2000).err(),
        Some(OrchestratorError::MoveIntoBotProject)
    );
    assert_eq!(
        OrchestratorError::MoveIntoBotProject.to_string(),
        "A thread cannot be moved into a bot's project."
    );
    // A fork may leave the bot's project, and stay where it is.
    assert!(decide(&s, move_thread("f1", "prj_bot_a"), 2000).is_ok());
    assert!(decide(&s, move_thread("f1", "p1"), 2000).is_ok());
}

#[test]
fn deleting_the_bot_archives_its_whole_project() {
    let mut s = home_state();
    fork_home(&mut s, "f1");
    // The cancelled turn of the home thread may still be winding down.
    let send = OrchestrationCommand::SendTurn {
        sender: None,
        model_options: None,
        thread_id: "home".into(),
        run_id: "r1".into(),
        text: "go".into(),
        attachments: vec![],
        model_id: None,
        provider_instance_id: None,
        runtime_mode: None,
        interaction_mode: None,
    };
    let d = decide(&s, send, 1700).unwrap();
    apply(&mut s, &d);
    assert!(thread_is_working(&s.threads["home"].run_state));
    let delete_project = OrchestrationCommand::DeleteProject {
        project_id: "prj_bot_a".into(),
    };
    assert_eq!(
        decide(&s, delete_project.clone(), 1800).err(),
        Some(OrchestratorError::BotHomeThreadDelete)
    );
    archive_home(&mut s);
    assert_eq!(s.threads["home"].archived_at_ms, Some(2500));
    assert_eq!(s.threads["f1"].archived_at_ms, Some(2500));
    assert_eq!(
        s.threads["t1"].archived_at_ms, None,
        "other projects untouched"
    );
    assert!(decide(&s, delete_project, 3000).is_ok());
}

fn start_turn(s: &mut OrchestratorState, thread_id: &str, at: i64) {
    let send = OrchestrationCommand::SendTurn {
        sender: None,
        model_options: None,
        thread_id: thread_id.into(),
        run_id: format!("r_{thread_id}"),
        text: "go".into(),
        attachments: vec![],
        model_id: None,
        provider_instance_id: None,
        runtime_mode: None,
        interaction_mode: None,
    };
    let d = decide(s, send, at).unwrap();
    apply(s, &d);
    assert!(thread_is_working(&s.threads[thread_id].run_state));
}

/// R3-m1: deleting a bot cancels its turn first, and the cancel is asynchronous. The archive
/// of bot deletion (`force`) does not wait for it; a client archive still does.
#[test]
fn deleting_a_bot_mid_turn_archives_its_threads() {
    let mut s = home_state();
    fork_home(&mut s, "f1");
    start_turn(&mut s, "home", 1700);
    start_turn(&mut s, "f1", 1710);
    let archive_fork = OrchestrationCommand::ArchiveThread {
        thread_id: "f1".into(),
        archived: true,
    };
    assert_eq!(
        decide(&s, archive_fork, 1800).err(),
        Some(OrchestratorError::ThreadWorking),
        "a client archive still waits for the turn"
    );
    archive_home(&mut s);
    assert_eq!(s.threads["home"].archived_at_ms, Some(2500));
    assert_eq!(s.threads["f1"].archived_at_ms, Some(2500));
    assert_eq!(s.threads["t1"].archived_at_ms, None);
}

#[test]
fn unarchive_of_a_deleted_bots_home_thread_is_refused() {
    let mut s = home_state();
    archive_home(&mut s);
    let unarchive = |id: &str| OrchestrationCommand::ArchiveThread {
        thread_id: id.into(),
        archived: false,
    };
    assert_eq!(
        decide(&s, unarchive("home"), 3000).err(),
        Some(OrchestratorError::DeletedBotHomeThread)
    );
    assert_eq!(
        OrchestratorError::DeletedBotHomeThread.to_string(),
        "This thread belonged to a deleted bot and cannot be unarchived. Delete it instead."
    );
    // A live bot's home thread is not archived: unarchive is a no-op there.
    assert!(decide(&home_state(), unarchive("home"), 3000).is_ok());
}

/// Only the bots runtime makes a bot project or a `bot:` thread; `decide` (every client)
/// refuses each shape, `decide_for_bot_runtime` accepts them. A fork stays allowed.
#[test]
fn bot_projects_are_reserved_for_the_bots_runtime() {
    let mut s = home_state();
    let thread = |id: &str, project: &str, link: Option<&str>| OrchestrationCommand::CreateThread {
        thread_id: id.into(),
        project_id: project.into(),
        title: "Mine".into(),
        provider_instance_id: "claude-default".into(),
        model_id: None,
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        use_worktree: false,
        base_branch: None,
        parent_thread_id: None,
        link_origin: link.map(str::to_string),
        is_side_chat: false,
    };
    let project = OrchestrationCommand::CreateProject {
        project_id: "prj_bot_b".into(),
        name: "Mine".into(),
        root_path: "/tmp/mine".into(),
    };
    let refused = Some(OrchestratorError::BotProjectReserved);
    assert_eq!(decide(&s, project.clone(), 2000).err(), refused);
    let in_bot_project = thread("x1", "prj_bot_a", None);
    assert_eq!(decide(&s, in_bot_project.clone(), 2000).err(), refused);
    let bot_link = thread("x2", "p1", Some("bot:bot_a"));
    assert_eq!(decide(&s, bot_link.clone(), 2000).err(), refused);
    assert_eq!(
        OrchestratorError::BotProjectReserved.to_string(),
        "Bot projects are reserved for their bot."
    );
    assert!(decide(&s, thread("x3", "p1", Some("fork")), 2000).is_ok());
    for cmd in [project, in_bot_project, bot_link] {
        assert!(decide_for_bot_runtime(&s, cmd, 2000).is_ok());
    }
    fork_home(&mut s, "f1");
    assert_eq!(s.threads["f1"].project_id, "prj_bot_a");
}

/// R6-I1: a child of a thread already in the bot's project (side chat, a thread the provider
/// creates during a bot turn) is allowed there; a parentless thread, a parent in another
/// project, or a `bot:` link stays refused.
#[test]
fn children_of_a_bot_project_thread_are_allowed_there() {
    let s = home_state();
    let child = |id: &str, parent: Option<&str>, link: &str, side_chat: bool| {
        OrchestrationCommand::CreateThread {
            thread_id: id.into(),
            project_id: "prj_bot_a".into(),
            title: "Child".into(),
            provider_instance_id: "claude-default".into(),
            model_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: parent.map(str::to_string),
            link_origin: Some(link.into()),
            is_side_chat: side_chat,
        }
    };
    // Side chat from the home thread, and a thread the provider created during a bot turn.
    assert!(decide(&s, child("c1", Some("home"), "side_chat", true), 2000).is_ok());
    let tool = child("c2", Some("home"), "created_by_tool", false);
    assert!(decide(&s, tool, 2000).is_ok());
    let refused = Some(OrchestratorError::BotProjectReserved);
    // No parent, a parent elsewhere (t1 is in p1), a missing parent, a `bot:` link.
    assert_eq!(
        decide(&s, child("c3", None, "side_chat", true), 2000).err(),
        refused
    );
    assert_eq!(
        decide(&s, child("c4", Some("t1"), "side_chat", true), 2000).err(),
        refused
    );
    assert_eq!(
        decide(&s, child("c5", Some("gone"), "side_chat", true), 2000).err(),
        refused
    );
    assert_eq!(
        decide(&s, child("c6", Some("home"), "bot:bot_a", false), 2000).err(),
        refused
    );
}

/// R7-m1: after the bot is deleted its home thread is archived; no child attaches to it.
#[test]
fn no_child_attaches_to_an_archived_bot_thread() {
    let mut s = home_state();
    archive_home(&mut s);
    let side_chat = OrchestrationCommand::CreateThread {
        thread_id: "c1".into(),
        project_id: "prj_bot_a".into(),
        title: "Side chat".into(),
        provider_instance_id: "claude-default".into(),
        model_id: None,
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        use_worktree: false,
        base_branch: None,
        parent_thread_id: Some("home".into()),
        link_origin: Some("side_chat".into()),
        is_side_chat: true,
    };
    assert_eq!(
        decide(&s, side_chat, 3000).err(),
        Some(OrchestratorError::BotProjectReserved)
    );
}

/// The default project of a run that names none is never a bot's.
#[test]
fn default_project_skips_bot_projects() {
    let s = home_state();
    let mut projects: Vec<&Project> = s.projects.values().collect();
    projects.sort_by(|a, b| b.id.cmp(&a.id));
    assert_eq!(projects[0].id, "prj_bot_a", "the bot project comes first");
    let mut hooks = Hooks::default();
    install(&mut hooks);
    let reserved = |id: &str| hooks.is_reserved_project(id);
    assert_eq!(
        default_project(projects, &reserved).map(|p| p.id.as_str()),
        Some("p1")
    );
    let only_bot = s.projects.values().filter(|p| p.id == "prj_bot_a");
    assert!(default_project(only_bot, &reserved).is_none());
}

#[test]
fn delete_thread_refuses_a_bot_home_thread_until_the_bot_archived_it() {
    let mut s = home_state();
    let delete = |id: &str| OrchestrationCommand::DeleteThread {
        thread_id: id.into(),
    };
    assert_eq!(
        decide(&s, delete("home"), 2000).err(),
        Some(OrchestratorError::BotHomeThreadDelete)
    );
    assert_eq!(
        OrchestratorError::BotHomeThreadDelete.to_string(),
        "A bot's home thread cannot be deleted. Delete the bot instead."
    );
    assert!(decide(&s, delete("t1"), 2000).is_ok(), "plain thread");
    archive_home(&mut s);
    assert!(decide(&s, delete("home"), 3000).is_ok(), "deleted bot");
}

#[test]
fn delete_project_refuses_a_project_holding_a_live_bot_home_thread() {
    let mut s = home_state();
    let delete = OrchestrationCommand::DeleteProject {
        project_id: "prj_bot_a".into(),
    };
    assert_eq!(
        decide(&s, delete.clone(), 2000).err(),
        Some(OrchestratorError::BotHomeThreadDelete)
    );
    archive_home(&mut s);
    assert!(decide(&s, delete, 3000).is_ok());
}

#[test]
fn update_thread_refuses_to_move_a_bot_home_thread_and_keeps_the_rest() {
    let s = home_state();
    let to = |pid: &str| move_thread("home", pid);
    assert_eq!(
        decide(&s, to("p1"), 2000).err(),
        Some(OrchestratorError::BotHomeThreadMove)
    );
    assert_eq!(
        OrchestratorError::BotHomeThreadMove.to_string(),
        "A bot's home thread cannot be moved."
    );
    assert!(decide(&s, to("prj_bot_a"), 2000).is_ok(), "same project");
    let rename = OrchestrationCommand::UpdateThread {
        thread_id: "home".into(),
        title: Some("Renamed".into()),
        provider_instance_id: None,
        model_id: Some("claude-opus-4-6".into()),
        runtime_mode: Some(RuntimeMode::Supervised),
        interaction_mode: Some(InteractionMode::Plan),
        pinned: Some(true),
        group_name: None,
        project_id: None,
    };
    assert!(decide(&s, rename, 2000).is_ok(), "rename, model, mode, pin");
    let fork = OrchestrationCommand::ForkThread {
        new_thread_id: "f1".into(),
        source_thread_id: "home".into(),
        up_to_ordinal: None,
        title: None,
    };
    assert!(decide(&s, fork, 2000).is_ok(), "fork");
}

#[test]
fn worktree_bound_refuses_a_bot_home_thread() {
    let s = home_state();
    let bind = |id: &str| OrchestrationCommand::WorktreeBound {
        thread_id: id.into(),
        branch: "fondation/x".into(),
        worktree_path: "/tmp/elsewhere".into(),
    };
    assert_eq!(
        decide(&s, bind("home"), 2000).err(),
        Some(OrchestratorError::BotHomeThreadMove)
    );
    assert!(decide(&s, bind("t1"), 2000).is_ok(), "plain thread");
}

#[test]
fn update_project_refuses_a_new_folder_for_a_bot_project() {
    let s = home_state();
    let update =
        |pid: &str, name: Option<&str>, root: Option<&str>| OrchestrationCommand::UpdateProject {
            project_id: pid.into(),
            name: name.map(str::to_string),
            default_branch: None,
            default_provider_instance_id: None,
            default_runtime_mode: None,
            setup_script: None,
            auto_pull: None,
            root_path: root.map(str::to_string),
        };
    assert_eq!(
        decide(&s, update("prj_bot_a", None, Some("/Users/me/code")), 2000).err(),
        Some(OrchestratorError::BotHomeThreadMove)
    );
    assert!(decide(&s, update("prj_bot_a", Some("Scout 2"), None), 2000).is_ok());
    assert!(
        decide(
            &s,
            update("prj_bot_a", None, Some("/tmp/bots/a/work")),
            2000
        )
        .is_ok()
    );
    assert!(decide(&s, update("p1", None, Some("/tmp/other")), 2000).is_ok());
}
