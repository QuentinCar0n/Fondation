//! Plain words for a call to one of the daemon's own tools (`ToolActivityLabels.swift`): "Getting
//! preview browser status", "Failed to list simulators and emulators". Another tool keeps its name.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Phase {
    InProgress,
    Completed,
    Failed,
    Declined,
    Stopped,
}

/// Status of any provider.
pub(crate) fn phase(status: Option<&str>) -> Phase {
    match status.unwrap_or("").to_lowercase().as_str() {
        "completed" | "complete" | "success" | "succeeded" | "done" | "ok" => Phase::Completed,
        "failed" | "failure" | "error" | "errored" => Phase::Failed,
        "declined" | "denied" | "rejected" => Phase::Declined,
        "stopped" | "interrupted" | "cancelled" | "canceled" | "aborted" => Phase::Stopped,
        _ => Phase::InProgress,
    }
}

/// Tool name without the `mcp__<server>__` prefix of Claude; the old prefix of the daemon's tools
/// reads as the current one, so older threads keep their labels.
pub(crate) fn bare_name(name: &str) -> String {
    let bare = match name.starts_with("mcp__") {
        // The last `__`; for `mcp__x` it is the one of the prefix.
        true => name.rsplit_once("__").map_or(name, |(_, tool)| tool),
        false => name,
    };
    match bare.strip_prefix("t3_") {
        Some(tool) => format!("fondation_{tool}"),
        None => bare.to_string(),
    }
}

/// Tool, in progress, completed, base form.
type Row = (&'static str, &'static str, &'static str, &'static str);

/// Label of a call, or none when the tool is not one of the daemon's.
pub(crate) fn label(name: &str, summary: Option<&str>, status: Option<&str>) -> Option<String> {
    let tool = bare_name(name);
    let row = if tool == "preview_act" {
        act(summary)
    } else {
        TOOLS.iter().find(|row| row.0 == tool)?
    };
    let (_, doing, done, base) = *row;
    Some(match phase(status) {
        Phase::InProgress => doing.to_string(),
        Phase::Completed => done.to_string(),
        Phase::Failed => format!("Failed to {base}"),
        Phase::Declined => format!("Declined to {base}"),
        Phase::Stopped => format!("Stopped {}{}", doing[..1].to_lowercase(), &doing[1..]),
    })
}

/// `preview_act` names its action in its input.
fn act(summary: Option<&str>) -> &'static Row {
    let input = summary.unwrap_or("").replace(' ', "");
    let named = |row: &&Row| input.contains(&format!("\"action\":\"{}\"", row.0));
    ACTIONS.iter().find(named).unwrap_or(&OTHER_ACTION)
}

const ACTIONS: [Row; 6] = [
    (
        "hover",
        "Hovering in the preview browser",
        "Hovered in the preview browser",
        "hover in the preview browser",
    ),
    (
        "drag",
        "Dragging in the preview browser",
        "Dragged in the preview browser",
        "drag in the preview browser",
    ),
    (
        "press",
        "Pressing a key in the preview browser",
        "Pressed a key in the preview browser",
        "press a key in the preview browser",
    ),
    (
        "scroll",
        "Scrolling the preview browser",
        "Scrolled the preview browser",
        "scroll the preview browser",
    ),
    (
        "type",
        "Typing in the preview browser",
        "Typed in the preview browser",
        "type in the preview browser",
    ),
    (
        "select",
        "Choosing an option in the preview browser",
        "Chose an option in the preview browser",
        "choose an option in the preview browser",
    ),
];

const OTHER_ACTION: Row = (
    "",
    "Using the preview browser",
    "Used the preview browser",
    "use the preview browser",
);

const TOOLS: &[Row] = &[
    (
        "preview_status",
        "Getting preview browser status",
        "Got preview browser status",
        "get preview browser status",
    ),
    (
        "preview_resize",
        "Resizing the preview browser",
        "Resized the preview browser",
        "resize the preview browser",
    ),
    (
        "preview_set_appearance",
        "Setting preview browser appearance",
        "Set preview browser appearance",
        "set preview browser appearance",
    ),
    (
        "preview_wait_for",
        "Waiting for the preview page",
        "Waited for the preview page",
        "wait for the preview page",
    ),
    (
        "preview_recording_start",
        "Starting recording the preview browser",
        "Started recording the preview browser",
        "start recording the preview browser",
    ),
    (
        "preview_recording_stop",
        "Stopping recording the preview browser",
        "Stopped recording the preview browser",
        "stop recording the preview browser",
    ),
    (
        "fondation_preview_close",
        "Closing a preview tab",
        "Closed a preview tab",
        "close a preview tab",
    ),
    (
        "html_preview",
        "Previewing an HTML page",
        "Previewed an HTML page",
        "preview an HTML page",
    ),
    (
        "device_list",
        "Listing simulators and emulators",
        "Listed simulators and emulators",
        "list simulators and emulators",
    ),
    (
        "list_scheduled_tasks",
        "Listing scheduled tasks",
        "Listed scheduled tasks",
        "list scheduled tasks",
    ),
    (
        "schedule_task",
        "Scheduling a task",
        "Scheduled a task",
        "schedule a task",
    ),
    (
        "run_scheduled_task_now",
        "Running a scheduled task",
        "Requested a run of a scheduled task",
        "run a scheduled task",
    ),
    (
        "fondation_workflow_stop",
        "Stopping a workflow",
        "Requested a stop for a workflow",
        "stop a workflow",
    ),
    (
        "create_threads",
        "Creating threads",
        "Created threads",
        "create threads",
    ),
    (
        "fondation_thread_transfer",
        "Using thread transfers",
        "Used thread transfers",
        "use thread transfers",
    ),
    (
        "fondation_thread_organize",
        "Organizing a thread",
        "Organized a thread",
        "organize a thread",
    ),
    (
        "fondation_pending_request",
        "Answering pending questions",
        "Answered pending questions",
        "answer pending questions",
    ),
    (
        "fondation_thread_send_attachments",
        "Sending attachments",
        "Sent attachments",
        "send attachments",
    ),
    (
        "fondation_project_read",
        "Reading a project",
        "Read a project",
        "read a project",
    ),
    (
        "fondation_project_clone",
        "Cloning a repository",
        "Cloned a repository",
        "clone a repository",
    ),
    (
        "fondation_thread_send",
        "Sending a message",
        "Sent a message",
        "send a message",
    ),
    (
        "fondation_queue",
        "Editing a queued message",
        "Edited a queued message",
        "edit a queued message",
    ),
    (
        "orchestrator_capabilities",
        "Getting orchestration capabilities",
        "Got orchestration capabilities",
        "get orchestration capabilities",
    ),
    (
        "task_cancel",
        "Canceling a delegated task",
        "Requested cancellation of a delegated task",
        "cancel a delegated task",
    ),
    (
        "request_secret",
        "Asking for a secret",
        "Asked for a secret",
        "ask for a secret",
    ),
    (
        "fondation_environment_links",
        "Listing linked environments",
        "Listed linked environments",
        "list linked environments",
    ),
    (
        "fondation_environment_unlink",
        "Forgetting a linked environment",
        "Forgot a linked environment",
        "forget a linked environment",
    ),
    (
        "fondation_environment_read",
        "Reading environment preferences",
        "Read environment preferences",
        "read environment preferences",
    ),
    (
        "fondation_environment_preferences_update",
        "Updating environment preferences",
        "Updated environment preferences",
        "update environment preferences",
    ),
    (
        "fondation_mcp_server_update",
        "Setting up an MCP server",
        "Set up an MCP server",
        "set up an MCP server",
    ),
    (
        "link_pull_request",
        "Linking a pull request",
        "Linked a pull request",
        "link a pull request",
    ),
    (
        "link_pull_requests",
        "Linking pull requests",
        "Linked pull requests",
        "link pull requests",
    ),
    (
        "unlink_pull_request",
        "Unlinking a pull request",
        "Unlinked a pull request",
        "unlink a pull request",
    ),
    (
        "unwatch_pull_request",
        "Unwatching a pull request",
        "Stopped watching a pull request",
        "stop watching a pull request",
    ),
    (
        "list_thread_issues",
        "Checking linked issues",
        "Checked linked issues",
        "check linked issues",
    ),
    (
        "unlink_issue",
        "Unlinking an issue",
        "Unlinked an issue",
        "unlink an issue",
    ),
    (
        "set_issue_state",
        "Changing an issue's state",
        "Changed an issue's state",
        "change an issue's state",
    ),
];
