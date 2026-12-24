import Foundation

/// Plain-language line for a call to one of the daemon's own MCP tools (`collapsible` work log:
/// "Getting preview browser status", "Dragged in the preview browser", "Failed to list simulators and
/// emulators"...). The timeline shows it instead of the raw tool name; unknown tools keep their name.
public enum ToolActivity {
    public enum Phase: String, Sendable { case inProgress, completed, failed, declined, stopped }

    /// Five forms of one activity, in `Phase` order.
    struct Forms {
        let inProgress, completed, failed, declined, stopped: String
        func text(_ p: Phase) -> String {
            switch p {
            case .inProgress: inProgress
            case .completed: completed
            case .failed: failed
            case .declined: declined
            case .stopped: stopped
            }
        }
    }

    /// Item status from any provider ("running", "in_progress", "completed", "error"...).
    public static func phase(_ status: String?) -> Phase {
        switch (status ?? "").lowercased() {
        case "completed", "complete", "success", "succeeded", "done", "ok": .completed
        case "failed", "failure", "error", "errored": .failed
        case "declined", "denied", "rejected": .declined
        case "stopped", "interrupted", "cancelled", "canceled", "aborted": .stopped
        default: .inProgress
        }
    }

    /// Prefix of the daemon's tool names in threads recorded by older versions.
    static let legacyToolPrefix = "t3_"

    /// Tool name without the `mcp__<server>__` prefix Claude adds, with the old prefix of the
    /// daemon's tools read as the current one so older threads keep their labels.
    public static func bareName(_ name: String) -> String {
        var bare = name
        if name.hasPrefix("mcp__"), let r = name.range(of: "__", options: .backwards), r.lowerBound > name.startIndex {
            bare = String(name[r.upperBound...])
        }
        if bare.hasPrefix(legacyToolPrefix) { bare = "fondation_" + bare.dropFirst(legacyToolPrefix.count) }
        return bare
    }

    /// Label for one call, or nil when the tool is not one of the daemon's.
    public static func label(name: String, summary: String? = nil, status: String?) -> String? {
        let tool = bareName(name)
        let p = phase(status)
        if tool == "preview_act" { return actForms(summary).text(p) }
        return table[tool]?.text(p)
    }

    private static func f(_ ing: String, _ ed: String, _ base: String, gerund: String? = nil) -> Forms {
        // "Getting preview browser status" / "Got ..." / "Failed to get ..." / "Declined to get ..." / "Stopped getting ...".
        Forms(inProgress: ing, completed: ed, failed: "Failed to \(base)", declined: "Declined to \(base)",
              stopped: "Stopped \(gerund ?? ing.prefix(1).lowercased() + ing.dropFirst())")
    }

    /// `preview_act` names its action in the input: hover, drag, press, scroll, type, select, click.
    static func actForms(_ summary: String?) -> Forms {
        let s = (summary ?? "").replacingOccurrences(of: " ", with: "")
        func has(_ a: String) -> Bool { s.contains("\"action\":\"\(a)\"") }
        if has("hover") { return f("Hovering in the preview browser", "Hovered in the preview browser", "hover in the preview browser") }
        if has("drag") { return f("Dragging in the preview browser", "Dragged in the preview browser", "drag in the preview browser") }
        if has("press") { return f("Pressing a key in the preview browser", "Pressed a key in the preview browser", "press a key in the preview browser") }
        if has("scroll") { return f("Scrolling the preview browser", "Scrolled the preview browser", "scroll the preview browser") }
        if has("type") { return f("Typing in the preview browser", "Typed in the preview browser", "type in the preview browser") }
        if has("select") { return f("Choosing an option in the preview browser", "Chose an option in the preview browser", "choose an option in the preview browser") }
        return f("Using the preview browser", "Used the preview browser", "use the preview browser")
    }

    static let table: [String: Forms] = [
        // Browser.
        "preview_status": f("Getting preview browser status", "Got preview browser status", "get preview browser status"),
        "preview_resize": f("Resizing the preview browser", "Resized the preview browser", "resize the preview browser"),
        "preview_set_appearance": f("Setting preview browser appearance", "Set preview browser appearance", "set preview browser appearance"),
        "preview_wait_for": f("Waiting for the preview page", "Waited for the preview page", "wait for the preview page"),
        "preview_recording_start": f("Starting recording the preview browser", "Started recording the preview browser", "start recording the preview browser"),
        "preview_recording_stop": f("Stopping recording the preview browser", "Stopped recording the preview browser", "stop recording the preview browser"),
        "fondation_preview_close": f("Closing a preview tab", "Closed a preview tab", "close a preview tab"),
        "html_preview": f("Previewing an HTML page", "Previewed an HTML page", "preview an HTML page"),
        "media_send": f("Sending media", "Sent media", "send media"),
        // Devices.
        "device_list": f("Listing simulators and emulators", "Listed simulators and emulators", "list simulators and emulators"),
        // Scheduled tasks and workflows.
        "list_scheduled_tasks": f("Listing scheduled tasks", "Listed scheduled tasks", "list scheduled tasks"),
        "schedule_task": f("Scheduling a task", "Scheduled a task", "schedule a task"),
        "run_scheduled_task_now": f("Running a scheduled task", "Requested a run of a scheduled task", "run a scheduled task"),
        "fondation_workflow_stop": f("Stopping a workflow", "Requested a stop for a workflow", "stop a workflow"),
        // Threads.
        "create_threads": f("Creating chats", "Created chats", "create chats"),
        "fondation_thread_transfer": f("Using chat transfers", "Used chat transfers", "use chat transfers"),
        "fondation_thread_organize": f("Organizing a chat", "Organized a chat", "organize a chat"),
        "fondation_pending_request": f("Answering pending questions", "Answered pending questions", "answer pending questions"),
        "fondation_thread_send_attachments": f("Sending attachments", "Sent attachments", "send attachments"),
        "fondation_project_read": f("Reading a project", "Read a project", "read a project"),
        "fondation_project_clone": f("Cloning a repository", "Cloned a repository", "clone a repository"),
        "fondation_thread_send": f("Sending a message", "Sent a message", "send a message"),
        "fondation_queue": f("Editing a queued message", "Edited a queued message", "edit a queued message"),
        // Orchestration, environments, MCP.
        "orchestrator_capabilities": f("Getting orchestration capabilities", "Got orchestration capabilities", "get orchestration capabilities"),
        "task_cancel": f("Canceling a delegated task", "Requested cancellation of a delegated task", "cancel a delegated task"),
        "request_secret": f("Asking for a secret", "Asked for a secret", "ask for a secret"),
        "fondation_environment_links": f("Listing linked environments", "Listed linked environments", "list linked environments"),
        "fondation_environment_unlink": f("Forgetting a linked environment", "Forgot a linked environment", "forget a linked environment"),
        "fondation_environment_read": f("Reading environment preferences", "Read environment preferences", "read environment preferences"),
        "fondation_environment_preferences_update": f("Updating environment preferences", "Updated environment preferences", "update environment preferences"),
        "fondation_mcp_server_update": f("Setting up an MCP server", "Set up an MCP server", "set up an MCP server"),
        // Pull requests and issues.
        "link_pull_request": f("Linking a pull request", "Linked a pull request", "link a pull request"),
        "link_pull_requests": f("Linking pull requests", "Linked pull requests", "link pull requests"),
        "unlink_pull_request": f("Unlinking a pull request", "Unlinked a pull request", "unlink a pull request"),
        "unwatch_pull_request": f("Unwatching a pull request", "Stopped watching a pull request", "stop watching a pull request", gerund: "unwatching a pull request"),
        "list_thread_issues": f("Checking linked issues", "Checked linked issues", "check linked issues"),
        "unlink_issue": f("Unlinking an issue", "Unlinked an issue", "unlink an issue"),
        "set_issue_state": f("Changing an issue's state", "Changed an issue's state", "change an issue's state"),
    ]
}
