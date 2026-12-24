using Fondation.App.Core;
using Fondation.App.Git;
using uniffi.fondation_client_core;

namespace Fondation.App.Issues;

/// <summary>The issues of every project: filters, sort, views, hidden projects.</summary>
internal sealed class IssueList : ActivityList<ActivityIssue>
{
    public static readonly IReadOnlyList<(string Id, string Title)> Sorts = [("updated", Texts.Pulls_SortUpdated), ("newest", Texts.Issues_SortNewest)];

    private DeskIssues? view;
    private ulong? asked;

    public IssueList(AppModel app, ForgeModel forge) : base(app, forge, ActivityListKind.Issues) { }

    protected override string Prefix => "activity.issues.";

    /// <summary>The involvement is not kept in a view, as on the Mac.</summary>
    protected override IReadOnlyList<string> ViewSettings { get; } = ["sort", "state", "project", "label", "author"];

    protected override IReadOnlyList<(string Name, string Usual)> Filters { get; } =
        [("state", "open"), ("project", "all"), ("label", "any"), ("author", "anyone"), ("involvement", "all")];

    public IReadOnlyList<string> Authors => view?.authors ?? [];
    public IReadOnlyList<string> Labels => view?.labels ?? [];
    public string SortTitle => Setting("sort") == "newest" ? Texts.Issues_SortNewest : Texts.Pulls_SortUpdated;
    public string RefreshTip => RefreshHint(Texts.Issues_Refresh, view?.info.errors ?? []);

    private HashSet<string> Hidden => [.. Setting("hidden").Split(',', StringSplitOptions.RemoveEmptyEntries)];

    public ListFace Face =>
        App.Shell.Projects.Count > 0 && App.Shell.Projects.All(p => Hidden.Contains(p.Id)) ? ListFace.AllHidden
        : App.Shell.Projects.Count == 0 || (Json is not null && view is { noTrackers: true }) ? ListFace.NoProject
        : Json is null || view is null ? Error.Length > 0 ? ListFace.Failed : ListFace.FirstLoad
        : Rows.Count > 0 ? ListFace.Rows
        : Query.Trim().Length > 0 ? ListFace.NothingFound
        : FiltersActive ? ListFace.NothingMatches
        : ListFace.Empty;

    /// <summary>A link asked for this one: its page opens.</summary>
    public event Action<ActivityIssue>? OpenAsked;

    protected override Func<Action> Parse(string json, string query)
    {
        var f = new DeskIssueFilters(Setting("sort"), Setting("project"), Setting("label"), Setting("involvement"), Setting("author"), Setting("hidden"));
        return () =>
        {
            var next = Rust.DeskIssues(json, f, query);
            return () =>
            {
                view = next;
                Rows = next.rows;
                Loaded = (int)next.loaded;
            };
        };
    }

    public void Hide(string project) => Set("hidden", Rust.HideIssueProject(Setting("hidden"), project));

    public void ShowAll() => Set("hidden", "");

    public void Ask(ulong number)
    {
        asked = number;
        if (Json is not null) Answer();
    }

    protected override void Loaded_(bool ok) => Answer();

    private void Answer()
    {
        if (asked is not { } n || Rows.FirstOrDefault(i => i.number == n) is not { } found) return;
        asked = null;
        SelectedKey = found.key;
        OpenAsked?.Invoke(found);
    }

    public void Prefetch(ActivityIssue i) => Forge.Prefetch(i.projectId, i.number, true);

    /// <summary>"Start thread from issue". A failure shows a toast.</summary>
    public static async Task StartThreadAsync(AppModel app, ForgeModel forge, string project, ulong number, string title, string url)
    {
        var why = await forge.StartThreadAsync(project, $"#{number} {title}", Texts.Issue_FixMessage.Fill(("number", number), ("url", url), ("title", title)));
        if (why is not null) app.Toasts.Show(Shell.ToastKind.Error, Texts.Issue_StartFailed, why);
        else if (forge.LastThread is { } id) app.Shell.Open(id);
    }
}
