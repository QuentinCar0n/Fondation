using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Git;

public enum PullSpeed { Merge, Close, Ready, Reopen }

/// <summary>The pull requests of every project: filters, sort, views, and the quick actions of a row.</summary>
internal sealed class PullList : ActivityList<ActivityPullRequest>
{
    /// <summary>The sorts in the order of the menu, by the value of <c>activity.pr.sort</c>.</summary>
    public static readonly IReadOnlyList<(string Id, string Title)> Sorts =
    [
        ("readiness", Texts.Pulls_SortReadiness), ("blocked", Texts.Pulls_SortBlocked), ("updated", Texts.Pulls_SortUpdated),
        ("newest", Texts.Pulls_SortNewest), ("oldest", Texts.Pulls_SortOldest), ("largest", Texts.Pulls_SortLargest), ("smallest", Texts.Pulls_SortSmallest),
    ];

    private DeskPulls? view;
    private (ulong Number, string Url)? asked;

    public PullList(AppModel app, ForgeModel forge) : base(app, forge, ActivityListKind.PullRequests) { }

    protected override string Prefix => "activity.pr.";
    protected override IReadOnlyList<string> ViewSettings { get; } = ["sort", "state", "author", "draft", "review", "project"];

    protected override IReadOnlyList<(string Name, string Usual)> Filters { get; } =
    [
        ("state", "open"), ("author", "anyone"), ("draft", "all"), ("review", "all"), ("project", "all"), ("involvement", "all"), ("checks", "all"), ("label", "any"),
    ];

    public IReadOnlyList<string> Authors => view?.authors ?? [];
    public IReadOnlyList<string> Labels => view?.labels ?? [];
    public string SortTitle => Sorts.FirstOrDefault(s => s.Id == Setting("sort")).Title ?? "";
    public string ProviderTitle => Setting("provider") == "all" ? Texts.List_All : "GitHub";
    public string RefreshTip => RefreshHint(Texts.Pulls_Refresh, view?.info.errors ?? []);

    public ListFace Face =>
        App.Shell.Projects.Count == 0 ? ListFace.NoProject
        : Json is not null && view is { info.ghAvailable: false } ? ListFace.HostToolMissing
        : Json is null || view is null ? Error.Length > 0 ? ListFace.Failed : ListFace.FirstLoad
        : Rows.Count > 0 ? ListFace.Rows
        : Query.Trim().Length > 0 ? ListFace.NothingFound
        : FiltersActive ? ListFace.NothingMatches
        : ListFace.Empty;

    /// <summary>The rows with a write under way.</summary>
    public string? BusyKey { get; private set; }

    /// <summary>The question to put over the window.</summary>
    public event Action<ForgeAsk>? Asked;

    /// <summary>A link asked for this one: its page opens.</summary>
    internal event Action<ActivityPullRequest>? OpenAsked;

    protected override Func<Action> Parse(string json, string query)
    {
        var f = new DeskPullFilters(Setting("sort"), Setting("author"), Setting("draft"), Setting("review"), Setting("involvement"), Setting("checks"), Setting("label"),
            Setting("project"), Setting("provider"));
        return () =>
        {
            var next = Rust.DeskPulls(json, f, query);
            return () =>
            {
                view = next;
                Rows = next.rows;
                Loaded = (int)next.loaded;
            };
        };
    }

    /// <summary>Opens a pull request by its number, or by its address when several repositories have that number.</summary>
    public void Ask(ulong number, string url)
    {
        asked = (number, url);
        if (Json is not null) Answer();
    }

    protected override void Loaded_(bool ok) => Answer();

    private void Answer()
    {
        if (asked is not { } a || Json is not { } json) return;
        ActivityPullRequest? found;
        try { found = Rust.ActivityPullRequests(json).items.Find(p => p.number == a.Number && (a.Url.Length == 0 || Rust.SamePullRequest(a.Url, p.url))); }
        catch (LogicException) { return; }
        if (found is null)
        {
            // Not in what is loaded: closed, or older. The host has it.
            if (Loading) return;
            asked = null;
            if (a.Url.Length > 0) App.OpenLink(a.Url);
            return;
        }
        asked = null;
        SelectedKey = found.key;
        OpenAsked?.Invoke(found);
    }

    internal void Prefetch(ActivityPullRequest p) => Forge.Prefetch(p.projectId, p.number, false);

    // Quick actions

    internal static IReadOnlyList<PullSpeed> SpeedOf(ActivityPullRequest p) => p.state.ToUpperInvariant() switch
    {
        "OPEN" => [p.isDraft ? PullSpeed.Ready : PullSpeed.Merge, PullSpeed.Close],
        "CLOSED" => [PullSpeed.Reopen],
        _ => [],
    };

    internal async Task SpeedAsync(ActivityPullRequest p, PullSpeed speed)
    {
        var n = ("number", (object)p.number);
        var method = Forge.MergeMethod;
        string? head = null;
        if (speed == PullSpeed.Merge)
        {
            // The merge carries the head that was there when the question opened.
            var read = await Forge.DetailAsync(p.projectId, p.number, false);
            if (read.Ok) head = Try(() => Rust.ForgePullRequest(read.Body).pullRequest.headOid);
        }
        var (title, message, confirm, done, action) = speed switch
        {
            PullSpeed.Merge => (Texts.Pull_MergeTitle.Fill(n), Texts.Pulls_MergeText.Fill(("method", Rust.MergeMethodLabel(method)), ("base", p.baseRef), ("project", p.projectName)),
                Texts.Pulls_MergeOne.Fill(n), Texts.Pulls_Merged.Fill(n), (ForgeAction)new ForgeAction.PrMerge(method, false, head)),
            PullSpeed.Close => (Texts.Pull_CloseTitle.Fill(n), Texts.Pulls_CloseText.Fill(("title", p.title)), Texts.Pulls_CloseOne.Fill(n), Texts.Pull_Closed.Fill(n), new ForgeAction.PrClose(null)),
            PullSpeed.Ready => (Texts.Pull_ReadyTitle.Fill(n), Texts.Pull_ReadyText, Texts.Pull_Ready, Texts.Pulls_Ready.Fill(n), new ForgeAction.PrReady()),
            _ => (Texts.Pull_ReopenTitle.Fill(n), Texts.Pull_ReopenText, Texts.Pull_Reopen, Texts.Pull_Reopened.Fill(n), new ForgeAction.PrReopen()),
        };
        Asked?.Invoke(new ForgeAsk(title, message, confirm, async _ =>
        {
            BusyKey = p.key;
            Tell();
            var why = await Forge.ActAsync(p.projectId, p.number, action);
            BusyKey = null;
            Say(why is null ? new(done, false) : new(why, true));
            if (why is null) await ReloadAsync();
        }, speed == PullSpeed.Close));
    }

    // The sweep: pressed on Close, over other rows, released

    public string? SweepOrigin { get; private set; }
    public IReadOnlyList<string> Swept { get; private set; } = [];

    /// <summary>The pointer is over this row, with Close held since <paramref name="from"/>.</summary>
    public void Sweep(string from, string to)
    {
        SweepOrigin = from;
        Swept = Rust.SweptPullRequests([.. Rows.Select(r => r.key)], [.. Rows.Where(r => r.state.Equals("OPEN", StringComparison.OrdinalIgnoreCase)).Select(r => r.key)], from, to);
        Tell();
    }

    /// <summary>True: several were marked and are closed now, without a question. False: the click asks as usual.</summary>
    public bool EndSweep(bool cancelled = false)
    {
        var batch = Rows.Where(r => Swept.Contains(r.key)).ToList();
        (SweepOrigin, Swept) = (null, []);
        Tell();
        if (cancelled || batch.Count < 2) return false;
        _ = CloseAllAsync(batch);
        return true;
    }

    private async Task CloseAllAsync(List<ActivityPullRequest> batch)
    {
        var closed = new List<string>();
        string? failure = null;
        foreach (var p in batch)
        {
            BusyKey = p.key;
            Tell();
            if (await Forge.ActAsync(p.projectId, p.number, new ForgeAction.PrClose(null)) is { } why) failure = Texts.Pulls_CouldNotClose.Fill(("number", p.number), ("error", why));
            else closed.Add($"#{p.number}");
        }
        BusyKey = null;
        Say(failure is null ? new(Texts.Pulls_ClosedAll.Fill(("numbers", string.Join(", ", closed))), false) : new(failure, true));
        await ReloadAsync();
    }

    private static T? Try<T>(Func<T> read)
    {
        try { return read(); }
        catch (LogicException) { return default; }
    }
}
