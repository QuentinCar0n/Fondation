using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Conversation;

/// <summary>A sub-agent of the open thread, as the panel lists it.</summary>
public sealed class AgentRow
{
    internal AgentRow(ThreadView thread, bool stopped)
    {
        Thread = thread;
        Stopped = stopped;
        State = stopped ? AgentRunState.Stopped : Rust.AgentRunState(Json(thread));
        Title = Rust.AgentCleanTitle(thread.title, null);
    }

    internal ThreadView Thread { get; }
    public string Id => Thread.id;
    public string Title { get; }
    internal AgentRunState State { get; }

    /// <summary>Stopped here: said at once, before the daemon does.</summary>
    public bool Stopped { get; }
    public bool Running => !Stopped && ThreadStatuses.IsWorking(Thread.status);
    public bool Failed => !Stopped && Thread.status is "failed" or "error";
    public long? StartedAt => Thread.runStartedAtMs;
    public long? EndedAt => Thread.runStartedAtMs is { } s && Thread.runDurationMs is { } d ? s + (long)d : null;

    /// <summary>What a screen reader says after the title.</summary>
    public string Status => Stopped ? Texts.Agents_Stopped : Failed ? Texts.Agents_Failed : Thread.status switch
    {
        "starting" => Texts.Agents_Starting,
        "running" or "compacting" or "awaiting_checkpoint" => Texts.Agents_Running,
        "awaiting_input" => Texts.Agents_Waiting,
        _ => Texts.Agents_Done,
    };

    internal static string Json(ThreadView t) => System.Text.Json.JsonSerializer.Serialize(new
    {
        t.id, project_id = t.projectId ?? "", t.title, run_state = new { kind = t.status, started_at_ms = t.runStartedAtMs, duration_ms = t.runDurationMs },
        pending_approvals = t.pendingApprovals, pending_request_kind = t.pendingRequestKind,
    });
}

/// <summary>The agents of one workflow; without a name, those of none.</summary>
public sealed record AgentGroup(string Name, IReadOnlyList<AgentRow> Members)
{
    public int Running => Members.Count(m => m.Running);
}

/// <summary>
/// The surface "Subagents" (SubagentsPanel.swift): the sub-agents of the open thread by workflow, or one of them,
/// read only. Lives on the UI thread.
/// </summary>
public sealed class AgentsViewModel
{
    private readonly AppModel app;
    private readonly HashSet<string> stopped = [], closed = [];

    internal AgentsViewModel(AppModel app)
    {
        this.app = app;
        Page = new ThreadPageViewModel(app.Core, app.Prefs, app.Post, app.Log);
        app.Core.Event += e => { if (e is CoreEvent.TimelineChanged t) app.Post(() => Page.Refresh(t.ThreadId)); };
        app.Facts.Changed += Refresh;
        app.Shell.ThreadChanged += (_, _) => { stopped.Clear(); Close(); };
        Refresh();
    }

    public IReadOnlyList<AgentGroup> Groups { get; private set; } = [];

    /// <summary>The timeline of the agent that is open.</summary>
    public ThreadPageViewModel Page { get; }

    /// <summary>The agent the panel shows; null: the list.</summary>
    public AgentRow? Opened { get; private set; }

    public event Action? Changed;

    /// <summary>Something runs in the workflow of the agent that is open.</summary>
    public bool WorkflowRuns => Opened?.Thread.groupName is { Length: > 0 } name && Groups.Any(g => g.Name == name && g.Running > 0);

    public int Running => Groups.Sum(g => g.Running);

    public bool IsClosed(string group) => closed.Contains(group);

    public void Toggle(string group)
    {
        if (!closed.Remove(group)) closed.Add(group);
        Changed?.Invoke();
    }

    public void Open(string id)
    {
        Opened = Row(id);
        if (Opened is null) return;
        if (Page.ThreadId != id) _ = Page.OpenAsync(id);
        Changed?.Invoke();
    }

    public void Close()
    {
        Opened = null;
        if (Page.ThreadId is not null) _ = Page.OpenAsync(null);
        Refresh();
    }

    public void Stop(AgentRow agent)
    {
        stopped.Add(agent.Id);
        _ = app.Threads.StopAsync(agent.Id);
        Refresh();
    }

    public void StopWorkflow(string name)
    {
        foreach (var m in Groups.Where(g => g.Name == name).SelectMany(g => g.Members).Where(m => m.Running).ToList()) Stop(m);
    }

    public void Retry(AgentRow agent)
    {
        stopped.Remove(agent.Id);
        _ = app.Conversation.SendAsync(agent.Id, "Retry");
        Refresh();
    }

    private AgentRow? Row(string id) => app.Facts.Thread(id) is { } t ? new AgentRow(t, stopped.Contains(id)) : null;

    private void Refresh()
    {
        var open = app.Shell.ThreadId;
        // In the order each workflow was first seen, as on the Mac.
        Groups = open is null ? [] : [.. app.Facts.Threads.Where(t => t.parentThreadId == open && !t.isSideChat && t.linkOrigin != "fork")
            .GroupBy(t => t.groupName ?? "").Select(g => new AgentGroup(g.Key, [.. g.Select(t => new AgentRow(t, stopped.Contains(t.id)))]))];
        if (Opened is { } now) Opened = Row(now.Id) ?? now;
        Changed?.Invoke();
    }
}
