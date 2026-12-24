using Fondation.App.Conversation;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Automations;

/// <summary>
/// The automations of the machine: the list of the sidebar, the page of one, its queue, its nights, its reports
/// (AutomationsStore.swift). What they hold is in the core (<see cref="AutomationBook"/>); this class sends the calls.
/// Lives on the UI thread.
/// </summary>
public sealed class AutomationsModel
{
    public const string Extension = "dev.fondation.automations";
    private readonly AppModel app;
    private readonly AutomationBook book = new();
    private readonly ExtensionCatalog extensions = new();
    private readonly Dictionary<string, List<AutomationRunItem>> items = [];
    private readonly Action<string, string, string, Action>? notify;
    private Uri? machine;

    /// <param name="notify">Shows a notification of Windows: its id, its title, its text, what a click does.</param>
    public AutomationsModel(AppModel app, Action<string, string, string, Action>? notify = null)
    {
        (this.app, this.notify) = (app, notify);
        View = book.View();
        app.Core.Event += e =>
        {
            if (e is CoreEvent.ConnectionChanged { State: CoreConnection.Online }) app.Post(() => _ = LoadAsync());
            if (e is CoreEvent.Stream s && (s.Name.Length == 0 || s.Name.StartsWith("extension", StringComparison.Ordinal))) app.Post(() => _ = LoadAsync());
        };
    }

    public event Action? Changed;

    internal AutomationsView View { get; private set; }

    /// <summary>The machine has automations, and their extension is on.</summary>
    public bool Shown => View.available && Enabled;
    public bool Enabled => extensions.IsEnabled(Extension);

    /// <summary>The words of the last call that failed.</summary>
    public string? Error { get; private set; }

    internal static LocalClock Clock(AppModel app)
    {
        var now = DateTimeOffset.Now;
        var hour24 = app.Prefs.Text(Conversation.Clock.Key) switch
        {
            "12h" => false,
            "24h" => true,
            _ => System.Globalization.CultureInfo.CurrentCulture.DateTimeFormat.ShortTimePattern.Contains('H'),
        };
        return new LocalClock(now.ToUnixTimeMilliseconds(), (int)now.Offset.TotalMinutes, hour24);
    }

    internal string Pill(Automation a) => Rust.AutomationNightPill(a, Clock(app));
    internal string Night(AutomationRun run) => Rust.AutomationNightText(run, Clock(app));

    /// <summary>Reads the list every 30 seconds while the window is there.</summary>
    public async Task FollowAsync(CancellationToken stop)
    {
        try
        {
            while (!stop.IsCancellationRequested)
            {
                await LoadAsync();
                await Task.Delay(TimeSpan.FromSeconds(30), stop);
            }
        }
        catch (OperationCanceledException) { }
    }

    public async Task LoadAsync()
    {
        if (app.Core.BaseUrl is not { } url || app.Core.Connection != CoreConnection.Online) return;
        if (machine != url)
        {
            machine = url;
            book.Reset();
            extensions.Reset();
            items.Clear();
        }
        await ReadAll();
        var (epoch, answer) = (extensions.Epoch(), await app.Core.RunAsync(Rust.ExtensionsPlan()));
        if (answer.Status != 0) extensions.Listed(epoch, (ushort)answer.Status, answer.Body);
        Tell();
        if (notify is null || !Shown) return;
        List<AutomationDigest> digests;
        try { digests = Rust.AutomationDigestsToAnnounce(app.Prefs.State, View.automations); }
        catch (StateException e) { app.Log($"automations: {e.GetType().Name}"); return; }
        foreach (var d in digests) notify("automation-" + d.runId, d.title, d.body, () => app.Shell.ShowPage(PageIds.Automation, d.automationId));
    }

    private void Tell()
    {
        View = book.View();
        Changed?.Invoke();
    }

    private async Task<bool> Read(AutomationCall call, Func<ulong, ushort, string, bool> take)
    {
        var epoch = book.Epoch();
        var answer = await app.Core.RunAsync(Rust.AutomationPlan(call));
        return take(epoch, (ushort)answer.Status, answer.Body);
    }

    private Task<bool> ReadAll() => Read(new AutomationCall.ReadAll(), book.ReadAll);

    internal IReadOnlyList<AutomationTemplate> Templates => book.Templates() is { Count: > 0 } list ? list : Rust.AutomationUsualTemplates();

    public async Task LoadTemplatesAsync()
    {
        if (await Read(new AutomationCall.Templates(), book.ReadTemplates)) Tell();
    }

    internal AutomationDetail? Detail(string id) => book.Detail(id);

    /// <summary>False: the automation is not there any more, and its page closes.</summary>
    public async Task<bool> LoadDetailAsync(string id)
    {
        var read = await Read(new AutomationCall.Read(id), (e, s, b) => book.ReadDetail(e, id, s, b));
        Tell();
        return read || !View.available || View.automations.Any(a => a.id == id);
    }

    internal IReadOnlyList<AutomationRunRow> Runs(string id) => book.Runs(id);
    internal IReadOnlyList<AutomationRunItem> Reports(string id) => book.Reports(id);

    public async Task LoadRunsAsync(string id)
    {
        await Read(new AutomationCall.Runs(id), (e, s, b) => book.ReadRuns(e, id, s, b));
        Tell();
    }

    public async Task LoadReportsAsync(string id)
    {
        await Read(new AutomationCall.Reports(id), (e, s, b) => book.ReadReports(e, id, s, b));
        Tell();
    }

    /// <summary>The issues of a night: read once, else those the page has of the last night.</summary>
    internal IReadOnlyList<AutomationRunItem> Items(string id, string run) => items.TryGetValue(run, out var read) ? read : Detail(id) is { lastRun: { } last } d && last.id == run ? d.lastRunItems : [];

    public async Task LoadItemsAsync(string id, string run)
    {
        if (items.ContainsKey(run)) return;
        var answer = await app.Core.RunAsync(Rust.AutomationPlan(new AutomationCall.RunItems(id, run)));
        if (!answer.Ok || Rust.AutomationRunItems(answer.Body) is not { Count: > 0 } list) return;
        items[run] = list;
        Tell();
    }

    /// <summary>What a night wrote is read again when it was the last one: it may still run.</summary>
    internal void Forget(string run) => items.Remove(run);

    /// <summary>The new automation, or why there is none.</summary>
    public async Task<(string? Id, string Error)> CreateAsync(string template)
    {
        var epoch = book.Epoch();
        var answer = await app.Core.RunAsync(Rust.AutomationPlan(new AutomationCall.Create(template, new AutomationChange())));
        if (book.Created(epoch, (ushort)answer.Status, answer.Body) is not { } made)
            return (null, Rust.AutomationErrorText((ushort)answer.Status, answer.Body) ?? Texts.Automation_CreateFailed);
        await ReadAll();
        Tell();
        return (made.id, "");
    }

    /// <summary>Null when it worked, else the words to show.</summary>
    internal async Task<string?> SendAsync(string id, AutomationCall call)
    {
        var answer = await app.Core.RunAsync(Rust.AutomationPlan(call));
        return await Done(id, answer);
    }

    /// <summary>After every write the automation and the list are read again, whether it worked or not.</summary>
    private async Task<string?> Done(string id, CoreAnswer answer)
    {
        Error = Rust.AutomationErrorText((ushort)answer.Status, answer.Body);
        if (id.Length > 0) await Read(new AutomationCall.Read(id), (e, s, b) => book.ReadDetail(e, id, s, b));
        await ReadAll();
        Tell();
        return Error;
    }

    /// <summary>The same for a write that changes what is shown before the machine answers. The Mac says nothing when it fails.</summary>
    private async Task Now(string id, CallPlan? plan)
    {
        if (plan is null) return;
        Tell();
        if (await Done(id, await app.Core.RunAsync(plan)) is { } why) app.Toasts.Show(ToastKind.Error, Texts.Automation_ChangeFailed, why);
    }

    /// <summary>The same as <see cref="SendAsync"/>, with a toast when it fails.</summary>
    internal async Task DoAsync(string id, AutomationCall call)
    {
        if (await SendAsync(id, call) is { } why) app.Toasts.Show(ToastKind.Error, Texts.Automation_ChangeFailed, why);
    }

    /// <summary>The row <paramref name="from"/> is dropped before the row <paramref name="to"/>.</summary>
    public Task ReorderAsync(string id, int from, int to) => Now(id, book.Reorder(id, [(uint)from], (uint)to));
    public Task MoveToFrontAsync(string id, string key) => Now(id, book.MoveToFront(id, key));
    public Task RemoveFromQueueAsync(string id, string key) => Now(id, book.RemoveFromQueue(id, key));
    public Task DismissAsync(string id, string item) => Now(id, book.DismissReview(id, item));

    /// <summary>Null when it is gone, else why not.</summary>
    public async Task<string?> DeleteAsync(string id)
    {
        var epoch = book.Epoch();
        var answer = await app.Core.RunAsync(Rust.AutomationPlan(new AutomationCall.Remove(id)));
        var why = book.Removed(epoch, id, (ushort)answer.Status, answer.Body);
        if (why is null) await ReadAll();
        Tell();
        return why;
    }

    /// <summary>The report of an issue in a folder of this PC, or null.</summary>
    internal async Task<string?> DownloadReportAsync(string id, AutomationRunItem item)
    {
        var report = Rust.AutomationReport(id, item);
        using var stop = new CancellationTokenSource(TimeSpan.FromMilliseconds(report.timeoutMs));
        var file = await app.Core.DownloadAsync(report.path, Path.Combine(Settings.AppPaths.Root, "automation-reports", report.fileName), stop.Token);
        if (file is null) app.Toasts.Show(ToastKind.Error, Texts.Automation_ReportFailed, Texts.Automation_ReportFailedDetail);
        return file;
    }
}

/// <summary>The fields of the tab Settings of an automation. What is not saved yet is never written over.</summary>
public sealed class AutomationForm
{
    private string loaded = "";

    public string Name { get; set; } = "";
    public string Label { get; set; } = "";
    public string Start { get; set; } = "";
    public string End { get; set; } = "";
    public SortedSet<long> Days { get; } = [];
    public double Budget { get; set; }
    public string Engine { get; set; } = "";
    public int Tries { get; set; }
    public bool Draft { get; set; }
    public bool AllProjects { get; set; }
    public SortedSet<string> Projects { get; } = new(StringComparer.Ordinal);

    private string Fields => string.Join('|', Name, Label, Start, End, string.Join(',', Days), Budget, Engine, Tries, Draft, AllProjects, string.Join(',', Projects));

    /// <summary>Nothing was typed since the last load or save.</summary>
    public bool Untouched => Fields == loaded;

    /// <summary>False: kept as it is, there are edits.</summary>
    internal bool Load(Automation a, bool force = false)
    {
        if (!force && !Untouched) return false;
        (Name, Label, Engine) = (a.name, a.settings.label, a.settings.provider ?? "");
        (Start, End) = (a.trigger.timeOfDay, a.trigger.endTime);
        (Budget, Tries, Draft) = (a.settings.budgetUsd, (int)a.settings.maxTries, a.settings.draftPr);
        Days.Clear();
        Days.UnionWith(a.trigger.weekdays);
        Projects.Clear();
        if (a.scope is AutomationScope.Projects some) Projects.UnionWith(some.projectIds);
        AllProjects = a.scope is AutomationScope.All;
        Saved();
        return true;
    }

    public void Saved() => loaded = Fields;

    internal AutomationChange Change => new(name: Name, scope: AllProjects ? new AutomationScope.All() : new AutomationScope.Projects([.. Projects]), timeOfDay: Start, endTime: End,
        weekdays: [.. Days], label: Label, budgetUsd: Budget, maxTries: Tries, draftPr: Draft, provider: Engine);
}
