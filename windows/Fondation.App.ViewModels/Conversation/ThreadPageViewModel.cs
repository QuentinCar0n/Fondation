using System.Text.Json;
using CommunityToolkit.Mvvm.ComponentModel;
using Fondation.App.Conversation;
using Fondation.App.Core;
using Fondation.App.Settings;
using uniffi.fondation_client_core;
using CoreEntry = uniffi.fondation_client_core.TimelineEntry;
using Entry = Fondation.App.Core.TimelineEntry;

namespace Fondation.App.Shell;

/// <summary>
/// The open thread: its rows as the core's <see cref="TimelineModel"/> makes them (grouping, folds, filters,
/// words). The model is fed and read off the UI thread, 25 times a second at most; only the rows that
/// changed come here. Lives on the UI thread.
/// </summary>
public sealed partial class ThreadPageViewModel : ObservableObject
{
    /// <summary>A reply being written shows 25 times a second.</summary>
    private static readonly TimeSpan Pace = TimeSpan.FromMilliseconds(40);

    /// <summary>For the tests: the model is read at once, on the thread of the call.</summary>
    internal static bool Inline { get; set; }

    private static readonly string[] OptionKeys =
        ["pref.chat.toolCalls", "pref.threads.responseStreaming", "fondation.theme.workingIndicator", "fondation.ui.mode", "fondation.theme"];

    private readonly ICoreClient core;
    private readonly ITimelineSource source;
    private readonly Prefs prefs;
    private readonly Action<string> log;
    private readonly TimelineFolds folds = new();
    private TimelineModel model;
    private List<TimelineProvider> providers = [];
    private List<string> skills = [];
    private Dictionary<string, SkillInfo> skillInfo = [];
    private string? skillsOf, children;
    private bool pumping, again, loaded;
    private int tries;

    public ThreadPageViewModel(ICoreClient core, Prefs prefs, Action<Action> post, Action<string> log)
    {
        this.core = core;
        this.prefs = prefs;
        this.log = log;
        source = (ITimelineSource)core;
        model = new TimelineModel(Options(), folds);
        core.Event += e => { if (e is CoreEvent.ConnectionChanged { State: CoreConnection.Online }) post(() => { if (!loaded) _ = RetryAsync(); }); };
        prefs.Changed += key => { if (OptionKeys.Contains(key)) post(SetOptions); };
    }

    public RowList Rows { get; } = new();

    /// <summary>A side chat: its requests can be answered, the other rows do nothing (<c>side_chat_actions</c> of the core).</summary>
    public bool Side { get; init; }

    [ObservableProperty] public partial string? ThreadId { get; private set; }

    /// <summary>Why the thread shows nothing, or "".</summary>
    [ObservableProperty] public partial string Message { get; private set; } = "";

    /// <summary>The load failed and there is nothing to show: "Couldn't load this chat", with Retry.</summary>
    [ObservableProperty] public partial bool LoadFailed { get; private set; }

    /// <summary>The page came, from the offline copy or the daemon: before it the column is empty.</summary>
    [ObservableProperty] public partial bool Shown { get; private set; }

    /// <summary>Only the offline copy yet: nothing in it can be acted on.</summary>
    [ObservableProperty] public partial bool Cached { get; private set; }

    [ObservableProperty] public partial bool HasEarlier { get; private set; }
    [ObservableProperty] public partial bool LoadingEarlier { get; private set; }
    [ObservableProperty] public partial bool Compacting { get; private set; }

    /// <summary>The live row at the end of the thread, or null.</summary>
    internal TimelineWorkingRow? Working { get; private set; }

    internal TimelineModel Model => model;

    internal IReadOnlyList<TimelineProvider> Providers => providers;

    /// <summary>The thread of the page, also when the shell does not list it (settled, archived).</summary>
    internal ThreadView? Thread => ThreadId is { } id ? source.Thread(id) : null;

    /// <summary>After each update of the rows: what moved is in <see cref="Rows"/>.</summary>
    public event Action? Updated;

    /// <summary>The user sent a message from this window, or asked for the end: the view goes there and follows.</summary>
    public event Action? EndAsked;

    /// <summary>Bring the row of this item in view; true: at the top, else in the middle; the last says whether it moves smoothly.</summary>
    public event Action<string, bool, bool>? JumpAsked;

    public void GoToEnd() => EndAsked?.Invoke();

    /// <summary>
    /// Shows an item: from the minimap, the find bar, a banner, a link to a message. One that is far above is
    /// loaded first when its ordinal is known.
    /// </summary>
    public async Task JumpAsync(string itemId, bool top = false, bool smooth = true, ulong? ordinal = null)
    {
        if (ThreadId is not { } id) return;
        if (RowOf(itemId) is null && ordinal is { } at)
        {
            try { await source.LoadAroundAsync(id, at); }
            catch (Exception e) when (e is not OutOfMemoryException) { log($"page around {at} not loaded: {e.GetType().Name}"); }
            await RefreshAsync();
        }
        if (ThreadId == id && RowOf(itemId) is { } row) JumpAsked?.Invoke(row.Id, top, smooth);
    }

    /// <summary>The row that shows the item, or the fold that holds it.</summary>
    public ConversationRow? RowOf(string itemId) => model.RowOf(itemId) is { } id ? Rows.FirstOrDefault(r => r.Id == id) : Rows.FirstOrDefault(r => r.Id == itemId);

    public async Task OpenAsync(string? threadId)
    {
        ThreadId = threadId;
        (loaded, tries) = (false, 0);
        model = new TimelineModel(Options(), folds);
        children = null;
        if (Rows.Count > 0) Rows.Clear();
        Message = "";
        (Shown, Cached, HasEarlier, LoadingEarlier, Compacting, LoadFailed) = (false, false, false, false, false, false);
        Working = null;
        Updated?.Invoke();
        if (threadId is not null) await LoadAsync(threadId);
    }

    /// <summary>Retry of a page that did not load.</summary>
    public async Task RetryAsync()
    {
        if (ThreadId is not { } id) return;
        LoadFailed = false;
        Message = "";
        await LoadAsync(id);
    }

    private async Task LoadAsync(string threadId)
    {
        // The offline copy, when the core has one, shows while the daemon answers.
        Refresh(threadId);
        try
        {
            await core.OpenThreadAsync(threadId);
        }
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            log($"thread not loaded: {e.GetType().Name}");
            // Not attached yet: it loads once the daemon is there.
            if (ThreadId != threadId || e is ClientException.InvalidState) return;
            if (e is ClientException.Server { code: 404 }) { Gone?.Invoke(threadId); return; }
            if (Rows.Count == 0)
            {
                Message = e is ClientException.Server s && s.detail is { Length: > 0 } why ? why : Texts.Move_NoAnswer;
                LoadFailed = true;
            }
            _ = AgainAsync(threadId);
            return;
        }
        if (ThreadId != threadId) return;
        loaded = true;
        await RefreshAsync();
        _ = ReadAboutAsync(threadId);
    }

    /// <summary>The daemon does not know the thread any more.</summary>
    public event Action<string>? Gone;

    /// <summary>Tries again behind "Retry": after 2, 4, 8 s, then every 15 s.</summary>
    private async Task AgainAsync(string threadId)
    {
        if (Inline) return;
        var mine = ++tries;
        await Task.Delay(TimeSpan.FromSeconds(Math.Min(15, 1 << Math.Min(mine, 4))));
        if (ThreadId == threadId && !loaded && mine == tries) await LoadAsync(threadId);
    }

    /// <summary>Call on the UI thread when the core says that the timeline changed.</summary>
    public void Refresh(string threadId)
    {
        if (ThreadId == threadId) _ = RefreshAsync();
    }

    /// <summary>The threads of the sub-agents, from the shell: their state shows in the cards.</summary>
    internal void SetChildren(IEnumerable<ThreadView> threads)
    {
        var json = JsonSerializer.Serialize(threads.Where(t => t.parentThreadId == ThreadId && ThreadId is not null).Select(t => new
        {
            t.id, project_id = t.projectId ?? "", t.title, provider_instance_id = t.providerInstanceId, model_id = t.modelId,
            run_state = new { kind = t.status, run_id = t.runId, started_at_ms = t.runStartedAtMs, duration_ms = t.runDurationMs }, pending_approvals = t.pendingApprovals,
            pending_request_kind = t.pendingRequestKind,
        }));
        if (json == children) return;
        children = json;
        try { model.SetChildThreads(json); }
        catch (LogicException e) { log($"sub-agents not read: {e.GetType().Name}"); }
        _ = RefreshAsync();
    }

    internal void SetWorktreeSetup(string? json)
    {
        model.SetWorktreeSetup(json);
        _ = RefreshAsync();
    }

    public void SetConnected(bool connected)
    {
        model.SetConnected(connected);
        _ = RefreshAsync();
    }

    internal void SetProviders(List<TimelineProvider> list)
    {
        providers = list;
        SetOptions();
    }

    // Folds: the choice of the user, kept while the app runs.

    internal void OpenWork(TimelineWork work, bool open)
    {
        folds.SetWorkOpen(work.runId, work.firstItemId, work.running, open);
        _ = RefreshAsync();
    }

    public void OpenPlan(string planId, bool open)
    {
        folds.SetPlanOpen(planId, open);
        _ = RefreshAsync();
    }

    public void OpenMessage(string itemId, bool open)
    {
        folds.SetMessageOpen(itemId, open);
        _ = RefreshAsync();
    }

    public async Task LoadEarlierAsync()
    {
        if (ThreadId is not { } id || LoadingEarlier || !HasEarlier) return;
        LoadingEarlier = true;
        try { await source.LoadEarlierAsync(id); }
        catch (Exception e) when (e is not OutOfMemoryException) { log($"earlier turns not loaded: {e.GetType().Name}"); }
        if (ThreadId != id) return;
        await RefreshAsync();
        LoadingEarlier = false;
    }

    /// <summary>"Load skipped turns" above this row.</summary>
    public async Task LoadGapAsync(ConversationRow row)
    {
        if (ThreadId is not { } id) return;
        try { await source.LoadGapAsync(id, row.Work?.firstItemId ?? row.Id); }
        catch (Exception e) when (e is not OutOfMemoryException) { log($"skipped turns not loaded: {e.GetType().Name}"); }
        await RefreshAsync();
    }

    /// <summary>"Edit from here" went through: what follows leaves now, before the daemon says so.</summary>
    internal void Truncate(ulong ordinal, ulong removed)
    {
        model.Truncate(ordinal, removed);
        _ = RefreshAsync();
    }

    /// <summary>The items that hold the words, in the order of the thread.</summary>
    public IReadOnlyList<string> Find(string query) => model.Find(query);

    /// <summary>What a skill of the project is, for the card of its chip.</summary>
    public SkillInfo? Skill(string name) => skillInfo.GetValueOrDefault(name);

    /// <summary>
    /// Brings <see cref="Rows"/> up to date. Calls that come while one runs make one more run, after the pace.
    /// </summary>
    internal async Task RefreshAsync()
    {
        if (pumping)
        {
            again = true;
            return;
        }
        pumping = true;
        try
        {
            do
            {
                again = false;
                if (ThreadId is not { } id) return;
                var (m, from) = (model, Environment.TickCount64);
                (TimelineFeed Feed, TimelineUpdate Update) Read() => (source.Feed(id, m), m.Update());
                var (feed, update) = Inline ? Read() : await Task.Run(Read);
                // Another thread was opened meanwhile: its own rows are on their way.
                if (!ReferenceEquals(m, model)) { again = true; continue; }
                Take(id, feed, update);
                var left = Pace - TimeSpan.FromMilliseconds(Environment.TickCount64 - from);
                if (!Inline && left > TimeSpan.Zero) await Task.Delay(left);
            }
            while (again);
        }
        finally { pumping = false; }
    }

    private void Take(string id, TimelineFeed feed, TimelineUpdate update)
    {
        Rows.Take((int)update.from, (int)update.removed, update.rows, data => new ConversationRow(data, e => Read(id, e)));
        Working = update.working;
        Compacting = update.compacting;
        HasEarlier = update.hasEarlier;
        Cached = feed.cached;
        if (Rows.Count > 0) (Message, LoadFailed) = ("", false);
        Shown = feed.open || Rows.Count > 0;
        Updated?.Invoke();
    }

    private Entry Read(string threadId, CoreEntry e)
    {
        var type = ItemTypes.Of(e.card);
        return new Entry(e.itemId, e.ordinal, ItemTypes.Role(e.card), ItemTypes.Words(e.card), e.card is TimelineCard.Assistant { reply.streaming: true })
        {
            Type = type, RunId = e.runId, Card = e.card, CreatedAtMs = e.createdAtMs, UpdatedAtMs = e.updatedAtMs,
            // The cards of the approvals read the fields of the item.
            Details = e.card is TimelineCard.Request or TimelineCard.ProposedPlan ? source.Details(threadId, e.itemId) : null,
        };
    }

    private void SetOptions()
    {
        model.SetOptions(Options());
        _ = RefreshAsync();
    }

    private TimelineOptions Options() => new(
        layout: TimelineLayout.Desktop,
        theme: prefs.Text("fondation.theme") switch { "claude" => TimelineTheme.Claude, "codex" => TimelineTheme.Codex, _ => TimelineTheme.Fondation },
        toolCalls: Rust.TimelineToolCalls(prefs.Text("pref.chat.toolCalls")),
        streaming: Rust.TimelineStreaming(prefs.Text("pref.threads.responseStreaming")),
        workingIndicator: Enum.TryParse<WorkingIndicator>(prefs.Text("fondation.theme.workingIndicator"), true, out var w) ? w : WorkingIndicator.Auto,
        simpleMode: prefs.Text("fondation.ui.mode") != "advanced",
        canOperate: true,
        providers: providers,
        skills: skills);

    /// <summary>The names of the accounts and the skills of the project: asked once for each project.</summary>
    private async Task ReadAboutAsync(string threadId)
    {
        if (providers.Count == 0 && (await core.GetAsync("/api/providers")).Json is { ValueKind: JsonValueKind.Array } list)
        {
            var read = list.EnumerateArray().Select(ProviderOf).ToList();
            if (read.Count > 0) SetProviders(read);
        }
        if (source.Thread(threadId)?.projectId is not { } project || project == skillsOf) return;
        skillsOf = project;
        if ((await core.GetAsync("/api/composer/catalog?project_id=" + Uri.EscapeDataString(project))).Json is not { ValueKind: JsonValueKind.Object } catalog) return;
        if (!catalog.TryGetProperty("skills", out var all) || all.ValueKind != JsonValueKind.Array) return;
        skillInfo = all.EnumerateArray().Select(s => new SkillInfo(Text(s, "name"), Text(s, "description"), Text(s, "path"))).DistinctBy(s => s.Name).ToDictionary(s => s.Name);
        skills = [.. skillInfo.Keys];
        SetOptions();
    }

    private static TimelineProvider ProviderOf(JsonElement p) => new(
        Text(p, "instance_id"), Text(p, "label"), Text(p, "driver_kind"), Text(p, "accent_color").Length > 0,
        p.TryGetProperty("models", out var m) && m.ValueKind == JsonValueKind.Array ? [.. m.EnumerateArray().Select(ModelOf)] : []);

    private static TimelineProviderModel ModelOf(JsonElement m) =>
        m.ValueKind == JsonValueKind.String ? new(m.GetString()!, m.GetString()!) : new(Text(m, "id"), Text(m, "label"));

    private static string Text(JsonElement of, string field) => of.TryGetProperty(field, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString()! : "";
}

/// <summary>A skill the user can name with <c>$</c>.</summary>
public sealed record SkillInfo(string Name, string Description, string Path);
