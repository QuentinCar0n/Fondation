using Fondation.App.Core;
using Fondation.App.Settings;
using uniffi.fondation_client_core;

namespace Fondation.App.Composer;

/// <summary>
/// The menu that <c>@ / $ #</c> and three backticks open over the composer (ComposerTriggerController). What opens
/// it, its lines and their order are the core's (<c>logic/composer/triggers</c>). Lives on the UI thread.
/// </summary>
public sealed class TriggerMenu(ICoreClient core, Prefs prefs)
{
    public static readonly TimeSpan PathsAfter = TimeSpan.FromMilliseconds(120);
    private const int MostPaths = 80;
    private const string SkillsKey = "pref.chat.showSkillsInSlashMenu";
    private ComposerTrigger? trigger;
    private List<ProjectPathEntry> paths = [];
    private ComposerCatalog catalog = new([], []);
    private List<ComposerPullRequest> pulls = [];
    private string? project, catalogOf, pullsOf;
    private bool catalogAsked, pullsLoaded;
    private (ComposerTriggerKind, uint, string)? dismissed;
    private CancellationTokenSource? asking;

    public event Action? Changed;

    internal ComposerTrigger? Trigger => trigger;
    internal List<ComposerTriggerItem> Items { get; private set; } = [];
    public bool IsOpen => trigger is not null;
    public int Highlighted { get; private set; }
    public bool Loading { get; private set; }

    internal ComposerTriggerItem? Current => Highlighted < Items.Count ? Items[Highlighted] : null;

    /// <summary>The name of the list for a screen reader.</summary>
    public string Title => trigger is { } t ? Rust.ComposerTriggerTexts(t.kind).title : "";

    /// <summary>What an empty list says.</summary>
    public string Message => trigger is { } t && Items.Count == 0 ? Rust.ComposerTriggerMessage(t, Loading, pullsLoaded, (uint)pulls.Count) : "";

    /// <summary>At each change of the text or of the place of the cursor.</summary>
    public void Update(string text, int cursor, string? projectId)
    {
        if (project != projectId)
        {
            project = projectId;
            paths = [];
            pulls = [];
            pullsOf = null;
            pullsLoaded = false;
        }
        var next = Rust.ComposerTrigger(text, (uint)Math.Clamp(cursor, 0, text.Length));
        if (next is null) dismissed = null;
        if (next is null || dismissed == Key(next)) { Close(); return; }
        dismissed = null;
        if (next == trigger) return;
        if (trigger?.kind != next.kind) Highlighted = 0;
        trigger = next;
        List();
        _ = LoadAsync(next);
    }

    public void Move(int by)
    {
        if (Items.Count == 0) return;
        Highlight((Highlighted + by + Items.Count) % Items.Count);
    }

    public void Highlight(int at)
    {
        if (at == Highlighted) return;
        Highlighted = at;
        Changed?.Invoke();
    }

    /// <summary>Escape: closed until the word changes.</summary>
    public void Dismiss()
    {
        dismissed = trigger is { } t ? Key(t) : null;
        Close();
    }

    /// <summary>The text with the line in it, and the command to run, if it is one.</summary>
    internal (ComposerEdit Edit, BuiltinCommand? Command)? Accept(string text, ComposerTriggerItem item)
    {
        if (trigger is not { } t) return null;
        var edit = Rust.ApplyComposerTrigger(text, t, item.insert);
        Close();
        return (edit, item.command);
    }

    /// <summary>A skill was added: the next menu reads the list again.</summary>
    public void ForgetCatalog() => catalogAsked = false;

    public void Close()
    {
        asking?.Cancel();
        Loading = false;
        if (trigger is null) return;
        trigger = null;
        Items = [];
        Highlighted = 0;
        Changed?.Invoke();
    }

    private static (ComposerTriggerKind, uint, string) Key(ComposerTrigger t) => (t.kind, t.start, t.query);

    private void List()
    {
        if (trigger is not { } t) return;
        var before = Current?.id;
        Items = Rust.ComposerTriggerItems(t, new ComposerSources(paths, catalog, pulls, Rust.IsAdvancedMode(prefs.State) && prefs.Bool(SkillsKey)));
        var same = before is null ? -1 : Items.FindIndex(i => i.id == before);
        Highlighted = same >= 0 ? same : Math.Clamp(Highlighted, 0, Math.Max(0, Items.Count - 1));
        Changed?.Invoke();
    }

    private async Task LoadAsync(ComposerTrigger t)
    {
        asking?.Cancel();
        var mine = asking = new CancellationTokenSource();
        switch (t.kind)
        {
            case ComposerTriggerKind.Mention when project is { } p:
                Loading = paths.Count == 0;
                try { await Task.Delay(PathsAfter, mine.Token); }
                catch (OperationCanceledException) { return; }
                var found = await core.GetAsync($"/api/projects/{p}/paths?q={Uri.EscapeDataString(t.query)}&limit={MostPaths}", mine.Token);
                if (mine.IsCancellationRequested) return;
                paths = found.Ok ? Rust.ProjectPathEntries(found.Body) : [];
                break;
            case ComposerTriggerKind.Slash or ComposerTriggerKind.Skill when !catalogAsked || catalogOf != project:
                (catalogAsked, catalogOf) = (true, project);
                Loading = catalog.skills.Count + catalog.commands.Count == 0;
                var answer = await core.GetAsync("/api/composer/catalog" + (project is null ? "" : "?project_id=" + Uri.EscapeDataString(project)));
                if (answer.Ok) catalog = Rust.ComposerCatalog(answer.Body); else catalogAsked = false;
                break;
            case ComposerTriggerKind.PullRequest when project is { } p && pullsOf != p:
                pullsOf = p;
                Loading = pulls.Count == 0;
                var list = await core.GetAsync($"/api/projects/{p}/prs");
                if (pullsOf != p) return;
                pulls = list.Ok ? Rust.ComposerPullRequests(list.Body) : [];
                pullsLoaded = true;
                break;
            default: return;
        }
        Loading = false;
        List();
    }
}
