using System.Text.Json;
using Fondation.App.Composer;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Surfaces;

/// <summary>
/// The card "Thread details": what it shows for the open thread, where it is, what a person chose to see in it. The rules
/// are the core's (<c>logic/misc/thread_details</c>). Lives on the UI thread.
/// </summary>
public sealed class DetailsModel
{
    public const string ItemsKey = "pref.threadDetails.items", OrderKey = "pref.threadDetails.order", BalanceKey = "pref.threadDetails.autoBalance", PinnedKey = "fondation.envCardPinned", LinkedKey = "fondation.linkedIssues.";
    private readonly AppModel app;
    private readonly ComposerViewModel? composer;
    private readonly HashSet<ulong> unwatched = [];
    private string? of;

    public DetailsModel(AppModel app, ProjectFacts facts, ComposerViewModel? composer)
    {
        (this.app, Project, this.composer) = (app, facts, composer);
        facts.Changed += Tell;
        app.Facts.Changed += Tell;
        app.Shell.Thread.Updated += Tell;
        app.Shell.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName is nameof(ShellViewModel.ThreadId) or nameof(ShellViewModel.ActiveProject)) Follow();
            else if (e.PropertyName is nameof(ShellViewModel.Panel) or nameof(ShellViewModel.Page))
            {
                if (!app.Shell.Panel.Open) Peek = false;
                Tell();
            }
        };
        app.Prefs.Changed += key => { if (key is ItemsKey or OrderKey or BalanceKey or PinnedKey || key.StartsWith(LinkedKey, StringComparison.Ordinal)) app.Post(Tell); };
        if (composer is not null)
        {
            composer.StateChanged += Tell;
            composer.Scripts.Changed += Tell;
        }
        app.Conversation.DetailsShown = Permanent;
    }

    public event Action? Changed;

    public ProjectFacts Project { get; }

    /// <summary>The card at the top right of the conversation, while the panel is closed.</summary>
    public bool Card { get; private set; } = true;

    /// <summary>The card under its button, over the thread, while the panel is open.</summary>
    public bool Peek { get; private set; }

    private bool HasPlace => app.Shell.Page is null && app.Shell.ActiveProject is not null;
    public bool Permanent => Card && HasPlace && !app.Shell.Panel.Open;
    public bool Peeking => Peek && HasPlace && app.Shell.Panel.Open && !app.Shell.Panel.Maximized;
    public bool Shown => Permanent || Peeking;
    public bool Pinned => app.Prefs.Bool(PinnedKey);

    private void Tell()
    {
        if (app.Conversation.DetailsShown != Permanent) app.Conversation.DetailsShown = Permanent;
        Changed?.Invoke();
    }

    /// <summary>The button, and its key: the card that belongs to the state of the panel.</summary>
    public void Toggle()
    {
        if (app.Shell.Panel.Open) Peek = !Peek; else Card = !Card;
        if (Shown) { _ = Project.RefreshGitAsync(); Follow(); }
        Tell();
    }

    public void Reveal()
    {
        if (app.Shell.Panel.Open) Peek = true; else Card = true;
        Follow();
        Tell();
    }

    /// <summary>A click beside the card, Escape.</summary>
    public void Close()
    {
        if (!Peek) return;
        Peek = false;
        Tell();
    }

    public void Pin() => app.Prefs.Set(PinnedKey, !Pinned);

    /// <summary>Opens a surface and keeps the card over the panel.</summary>
    public void OpenSurface(string id)
    {
        Peek = Shown;
        app.Shell.Panel = app.Shell.Panel.OpenTab(id);
        Tell();
    }

    /// <summary>Another thread or project: the servers are looked for again, the lists are read when there are none.</summary>
    private void Follow()
    {
        var now = $"{app.Shell.ThreadId}|{app.Shell.ActiveProject?.Id}";
        Tell();
        if (now == of || !Shown) return;
        of = now;
        _ = SearchServersAsync();
        _ = Project.ReadSchedulesAsync();
        _ = Project.ReadListsAsync();
    }

    // The choice and the order

    internal List<ThreadDetailsItem> Items => Rust.ThreadDetailsItems(app.Prefs.Text(ItemsKey));
    internal bool Has(string item) => Items.Find(i => i.id == item)?.visible == true;
    public void ToggleItem(string id) => app.Prefs.Set(ItemsKey, Rust.ThreadDetailsToggled(app.Prefs.Text(ItemsKey), id));
    public void Move(string block, int by) => app.Prefs.Set(OrderKey, Rust.ThreadDetailsMoved(app.Prefs.Text(OrderKey), block, by));
    public void Drop(string block, string target) => app.Prefs.Set(OrderKey, Rust.ThreadDetailsDropped(app.Prefs.Text(OrderKey), block, target));

    public void Reset()
    {
        app.Prefs.Reset(ItemsKey);
        app.Prefs.Reset(OrderKey);
    }

    internal List<List<ThreadDetailsBlock>> Sections => Rust.ThreadDetailsSections(app.Prefs.Text(ItemsKey), app.Prefs.Text(OrderKey),
        new(Repositories.Count > 0, Servers.Count > 0, Automations.Count > 0, Parent is not null || Agents.Count > 0, SideChats.Count > 0));

    // Environment

    internal ThreadView? Thread => app.Shell.ThreadId is null ? null : app.Shell.Current?.Full;
    public string? Folder => Thread?.worktreePath is { Length: > 0 } w ? w : app.Shell.ActiveProject is { RootPath.Length: > 0 } p ? p.RootPath : null;
    public bool IsDraft => app.Shell.ThreadId is null;
    public bool AutoBalance { get => app.Prefs.Bool(BalanceKey); set => app.Prefs.Set(BalanceKey, value); }
    public bool NewWorktree => IsDraft && composer?.UseWorktree == true;
    public WorktreeCandidate? Previous => IsDraft ? composer?.PreviousWorktree : null;
    public bool PreviousPicked => composer?.Picked is not null;
    public void SetWorktree(bool on) => composer?.SetWorktree(on);
    public void PickPrevious() => composer?.PickPrevious();

    /// <summary>The machine of the daemon, when it is not this PC: its folders cannot be opened here.</summary>
    public string? Remote => app.Core.BaseUrl is { IsLoopback: false } ? app.Shell.MachineName : null;

    public async Task OpenEditorAsync()
    {
        if (Remote is not null || app.Shell.ActiveProject is not { } p) return;
        var answer = await app.Core.PostAsync($"/api/projects/{Uri.EscapeDataString(p.Id)}/open-editor");
        if (!answer.Ok) app.Toasts.Show(ToastKind.Error, Texts.Details_EditorFailed, answer.Failure);
    }

    // Scripts

    public IReadOnlyList<ProjectScript> Scripts => app.Shell.ActiveProject is { } p ? composer?.Scripts.Of(p.Id) ?? [] : [];

    public void Run(ProjectScript script)
    {
        if (app.Shell.ActiveProject is not { } p || composer is null) return;
        OpenSurface("terminal");
        _ = composer.Scripts.RunAsync(p, script);
    }

    public void RemoveScript(ProjectScript script)
    {
        if (app.Shell.ActiveProject is { } p) composer?.Scripts.Remove(p.Id, script.Id);
    }

    public void Import(ProjectScript script)
    {
        if (app.Shell.ActiveProject is { } p) composer?.Scripts.Put(p.Id, script);
    }

    /// <summary>The actions that <c>fondation.json</c> of the project lists and that are not here under their name.</summary>
    public (string File, IReadOnlyList<ProjectScript> Scripts) Importable
    {
        get
        {
            if (Remote is not null || app.Shell.ActiveProject?.RootPath is not { Length: > 0 } root) return ("", []);
            foreach (var name in new[] { "fondation", "t3" }.Select(n => n + ".json"))
            {
                try
                {
                    var path = Path.Combine(root, name);
                    if (!File.Exists(path)) continue;
                    using var json = JsonDocument.Parse(File.ReadAllText(path));
                    var o = json.RootElement;
                    if (o.ValueKind != JsonValueKind.Object) continue;
                    if ((!o.TryGetProperty("scripts", out var list) || list.ValueKind != JsonValueKind.Array) && (!o.TryGetProperty("actions", out list) || list.ValueKind != JsonValueKind.Array)) return (name, []);
                    static string? Text(JsonElement e, string key) => e.TryGetProperty(key, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
                    return (name, [.. list.EnumerateArray().Where(e => e.ValueKind == JsonValueKind.Object).Select(e => (Name: Text(e, "name"), Command: Text(e, "command"), Json: e))
                        .Where(e => e.Name is not null && e.Command is not null && Scripts.All(s => s.Name != e.Name))
                        .Select(e => new ProjectScript(ProjectScript.NewId(), e.Name!, e.Command!) { Keybinding = Text(e.Json, "keybinding"), PreviewUrl = Text(e.Json, "previewUrl") })]);
                }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException) { }
            }
            return ("", []);
        }
    }

    // Branch, pull request, issues

    public string Branch => Project.Git?.Branch ?? Thread?.branch ?? "main";
    public PullRequestFacts? PullRequest => Project.PullRequests.FirstOrDefault(p => p.HeadRef == Branch && !unwatched.Contains(p.Number));

    public void StopWatching(ulong number)
    {
        unwatched.Add(number);
        Tell();
    }

    public Task FixAsync(PullRequestFacts pr) => app.Shell.ThreadId is { } id ? app.Conversation.SendAsync(id, $"Fix the review feedback on pull request #{pr.Number} ({pr.Url}).") : Task.CompletedTask;

    /// <summary>The issues the surface "Linked items" gave to the thread, among those that are loaded.</summary>
    public IReadOnlyList<IssueFacts> Issues
    {
        get
        {
            if (app.Shell.ThreadId is not { } id) return [];
            try
            {
                var numbers = JsonSerializer.Deserialize<List<ulong>>(app.Prefs.Text(LinkedKey + id) is { Length: > 0 } json ? json : "[]") ?? [];
                return numbers.Count == 0 ? [] : [.. Project.Issues.Where(i => numbers.Contains(i.Number))];
            }
            catch (JsonException) { return []; }
        }
    }

    /// <summary>"Uncommitted", or against the branch of the remote.</summary>
    public string ChangesAgainst => Project.Git is { Dirty: > 0 } || !Project.HasRemote ? Texts.Details_Uncommitted : Texts.Details_Against.Fill(("branch", Branch));

    // Other repositories

    private string RepositoriesKey => "fondation.threadRepos." + (app.Shell.ThreadId ?? "draft");

    public IReadOnlyList<string> Repositories
    {
        get
        {
            try { return JsonSerializer.Deserialize<List<string>>(app.Prefs.Text(RepositoriesKey) is { Length: > 0 } json ? json : "[]") ?? []; }
            catch (JsonException) { return []; }
        }
    }

    public void AddRepository(string folder)
    {
        if (!Repositories.Contains(folder)) SaveRepositories([.. Repositories, folder]);
    }

    public void RemoveRepository(string folder) => SaveRepositories([.. Repositories.Where(r => r != folder)]);

    private void SaveRepositories(List<string> list)
    {
        if (list.Count == 0) app.Prefs.Reset(RepositoriesKey); else app.Prefs.Set(RepositoriesKey, JsonSerializer.Serialize(list));
        Tell();
    }

    /// <summary>The branch of a folder, read in its <c>.git/HEAD</c> without starting git.</summary>
    public static string BranchOf(string folder)
    {
        try
        {
            var head = File.ReadAllText(Path.Combine(folder, ".git", "HEAD")).Trim();
            if (head.StartsWith("ref: refs/heads/", StringComparison.Ordinal)) return head["ref: refs/heads/".Length..];
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        return Texts.Details_Detached;
    }

    // Servers, automations

    internal IReadOnlyList<LocalServer> Servers { get; private set; } = [];

    /// <summary>The ports of this PC, read off the UI thread; the platform gives it.</summary>
    internal Func<(List<PortListener> Listeners, List<ProcessParent> Parents)>? Ports { get; set; }

    internal async Task SearchServersAsync()
    {
        // Another machine: its ports are not ours.
        if (Ports is not { } read || app.Core is not IServerSearch search || Remote is not null) return;
        var urls = Scripts.Select(s => s.PreviewUrl).OfType<string>().Where(u => u.Length > 0).ToList();
        var (listeners, parents) = await Task.Run(read);
        Servers = await search.ServersAsync(listeners, parents, urls);
        Tell();
    }

    public IReadOnlyList<ScheduleFacts> Automations => app.Shell.ActiveProject is not { } p ? []
        : [.. Project.Schedules.Where(s => s.ProjectId == p.Id && (s.LastThreadId is null || s.LastThreadId == app.Shell.ThreadId))];

    // Lineage

    internal ThreadView? Parent => Thread?.parentThreadId is { } id ? app.Facts.Thread(id) ?? app.Shell.Sidebar.Settled.FirstOrDefault(t => t.id == id) : null;
    private IEnumerable<ThreadView> Children => app.Shell.ThreadId is { } id ? app.Facts.Threads.Where(t => t.parentThreadId == id) : [];
    internal IReadOnlyList<ThreadView> Agents => [.. Children.Where(t => !t.isSideChat)];
    internal IReadOnlyList<ThreadView> SideChats => [.. Children.Where(t => t.isSideChat)];

    /// <summary>The last list of steps the agent wrote.</summary>
    internal IReadOnlyList<PlanStep> Tasks => app.Shell.Thread.Rows.LastOrDefault(r => r.Item?.Card is TimelineCard.Plan)?.Item?.Card is TimelineCard.Plan p ? p.plan.steps : [];
}
