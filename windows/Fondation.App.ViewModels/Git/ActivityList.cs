using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Git;

/// <summary>What stands in the place of the rows of a list.</summary>
public enum ListFace { Rows, FirstLoad, NoProject, HostToolMissing, Failed, NothingFound, NothingMatches, Empty, AllHidden }

/// <summary>
/// One of the two lists of the host, page by page: the copy of this PC first, then the daemon. A new state reads
/// another list; a failure keeps what is on screen. Lives on the UI thread.
/// </summary>
internal abstract class ActivityList<TRow>
{
    private readonly ActivityListKind kind;
    private int round;
    private int limit = FirstPage;

    /// <summary>State and limit of the list on screen, or null.</summary>
    private (string State, int Limit)? shown;

    /// <summary>Thirty rows, then thirty more when eight are left below.</summary>
    public const int FirstPage = 30, Step = 30, Ahead = 8;

    protected ActivityList(AppModel app, ForgeModel forge, ActivityListKind kind)
    {
        (App, Forge, this.kind) = (app, forge, kind);
        app.Prefs.Changed += key => { if (key.StartsWith(Prefix, StringComparison.Ordinal)) app.Post(() => Follow(key)); };
    }

    protected AppModel App { get; }
    public ForgeModel Forge { get; }

    /// <summary>"activity.pr.", "activity.issues.".</summary>
    protected abstract string Prefix { get; }

    /// <summary>The answer of the daemon on screen; null before the first.</summary>
    protected string? Json { get; private set; }

    public event Action? Changed;

    public IReadOnlyList<TRow> Rows { get; protected set; } = [];
    public bool Loading { get; private set; }

    /// <summary>Why there is no list at all.</summary>
    public string Error { get; private set; } = "";

    /// <summary>Why the list on screen is not the last one.</summary>
    public string RefreshError { get; private set; } = "";

    /// <summary>Why the next page did not come.</summary>
    public string MoreError { get; private set; } = "";

    public DateTime? SavedAt { get; private set; }
    public string Query { get; private set; } = "";

    /// <summary>The row the arrows are on, or the last one opened.</summary>
    public string? SelectedKey { get; set; }

    /// <summary>Green or red, above the rows.</summary>
    public ForgeBanner? Banner { get; private set; }

    /// <summary>The rows the daemon gave; a full page means there may be more.</summary>
    protected int Loaded { get; set; }

    public int ShownLimit => shown?.Limit ?? 0;
    private bool HasMore => ShownLimit > 0 && Loaded >= ShownLimit;
    private bool PagingMore => Loading && ShownLimit > 0 && limit > ShownLimit;

    /// <summary>What the foot of the list says; null: nothing.</summary>
    public (bool Failed, bool Loading)? Foot => MoreError.Length > 0 ? (true, false) : HasMore || PagingMore ? (false, true) : Rows.Count == 0 ? null : (false, false);

    public string Setting(string name) => App.Prefs.Text(Prefix + name);

    public void Set(string name, string value) => App.Prefs.Set(Prefix + name, value);

    /// <summary>The settings a view keeps.</summary>
    protected abstract IReadOnlyList<string> ViewSettings { get; }

    /// <summary>The filters and their rest value; a search and a sort are not filters.</summary>
    protected abstract IReadOnlyList<(string Name, string Usual)> Filters { get; }

    public bool FiltersActive => Filters.Any(f => Setting(f.Name) != f.Usual);

    public void ClearFilters()
    {
        foreach (var (name, rest) in Filters) if (Setting(name) != rest) Set(name, rest);
    }

    /// <summary>Works off the UI thread: gives what <see cref="Take"/> puts on screen.</summary>
    protected abstract Func<Action> Parse(string json, string query);

    // Views

    internal IReadOnlyList<SavedListView> Views => Rust.SavedListViews(Setting("views"));

    public void SaveView(string name) => Set("views", Rust.SaveListView(Setting("views"), name, ViewSettings.ToDictionary(s => s, Setting)));

    public void DeleteView(string name) => Set("views", Rust.DeleteListView(Setting("views"), name));

    internal void Apply(SavedListView view)
    {
        foreach (var name in ViewSettings) if (view.values.TryGetValue(name, out var value)) Set(name, value);
    }

    // Reading

    public void Search(string text)
    {
        if (text == Query) return;
        Query = text;
        _ = ShowAsync(Json);
    }

    public void Say(ForgeBanner? banner)
    {
        Banner = banner;
        Changed?.Invoke();
    }

    public Task ReloadAsync()
    {
        MoreError = "";
        return LoadAsync();
    }

    /// <summary>One page at a time, and not after a failure: the foot has Retry.</summary>
    public void More()
    {
        if (Json is null || !HasMore || PagingMore || MoreError.Length > 0) return;
        limit = ShownLimit + Step;
        _ = LoadAsync();
    }

    public async Task LoadAsync()
    {
        var (mine, state, wanted) = (++round, Setting("state"), limit);
        var sameState = shown?.State == state;
        if (!sameState && Forge.Recall(kind, state, wanted) is { } kept)
        {
            // Pages already scrolled in this session.
            (shown, limit) = ((state, kept.Limit), kept.Limit);
            (Error, MoreError) = ("", "");
            Loading = false;
            await ShowAsync(kept.Json);
            wanted = limit;
        }
        else
        {
            var paging = sameState && wanted > ShownLimit;
            if (shown != (state, wanted) && !paging && await Forge.CachedAsync(kind, state, wanted) is { } cached)
            {
                if (mine != round) return;
                (shown, SavedAt, Error) = ((state, wanted), cached.SavedAt, "");
                await ShowAsync(cached.Json);
            }
            else if (!sameState)
            {
                if (mine != round) return;
                shown = null;
                Json = null;
                Rows = [];
            }
        }
        if (mine != round) return;
        var next = shown?.State == state && wanted > ShownLimit;
        Loading = true;
        Changed?.Invoke();
        var answer = await Forge.ListAsync(kind, state, wanted);
        // Another filter took over.
        if (mine != round) return;
        Loading = false;
        if (answer.Ok)
        {
            (shown, SavedAt) = ((state, wanted), DateTime.UtcNow);
            (Error, RefreshError, MoreError) = ("", "", "");
            await ShowAsync(answer.Body);
        }
        else
        {
            var why = ForgeModel.Failure(answer);
            if (next) MoreError = why;
            else if (Json is not null) RefreshError = why;
            else Error = why;
            Changed?.Invoke();
        }
        if (mine == round) Loaded_(answer.Ok);
    }

    /// <summary>After an answer: a link that waits for its row.</summary>
    protected virtual void Loaded_(bool ok) { }

    private int drawing;

    private async Task ShowAsync(string? json)
    {
        Json = json;
        if (json is null) { Changed?.Invoke(); return; }
        var mine = ++drawing;
        var work = Parse(json, Query);
        Action take;
        try { take = await Task.Run(work); }
        catch (LogicException e)
        {
            Error = e.Message;
            Json = null;
            Changed?.Invoke();
            return;
        }
        if (mine != drawing) return;
        take();
        Changed?.Invoke();
    }

    private void Follow(string key)
    {
        if (key == Prefix + "state")
        {
            limit = FirstPage;
            MoreError = "";
            if (visible) _ = LoadAsync();
        }
        else if (key == Prefix + "views") Changed?.Invoke();
        else _ = ShowAsync(Json);
    }

    private bool visible;

    /// <summary>The page is on screen: the list is read, and follows its settings.</summary>
    public void Appear()
    {
        visible = true;
        _ = LoadAsync();
    }

    public void Disappear() => visible = false;

    // Keyboard

    /// <summary>Down (1) or up (-1): the row to bring on screen, or null.</summary>
    public string? Move(int by, IReadOnlyList<string> keys)
    {
        if (keys.Count == 0) return null;
        var at = keys.ToList().IndexOf(SelectedKey ?? "");
        at = at < 0 ? 0 : Math.Clamp(at + by, 0, keys.Count - 1);
        SelectedKey = keys[at];
        if (at >= keys.Count - Ahead) More();
        Changed?.Invoke();
        return SelectedKey;
    }

    /// <summary>"Refresh pull requests", when it was read, and the hosts that failed.</summary>
    protected string RefreshHint(string title, IEnumerable<ActivityError> errors)
    {
        var lines = new List<string> { title };
        if (SavedAt is { } at) lines.Add(Texts.List_Updated.Fill(("time", Rust.ListAge(new DateTimeOffset(at).ToUnixTimeMilliseconds(), ThreadBannersViewModel.Now))));
        lines.AddRange(errors.Select(e => $"{e.projectName}: {e.message}"));
        return string.Join('\n', lines);
    }

    protected void Tell() => Changed?.Invoke();
}
