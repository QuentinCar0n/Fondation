using Fondation.App.Controls;
using Fondation.App.Git;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using uniffi.fondation_client_core;

namespace Fondation.App.GitViews;

/// <summary>The pull requests of every project, and the page of the one that is open.</summary>
internal sealed partial class PullsPageView : UserControl, ITitleBarContent, IPageHeader
{
    private readonly AppServices services;
    private readonly GitServices git;
    private readonly PullList list;
    private readonly ListHeader header;
    private readonly ContentControl title = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false, HorizontalAlignment = HorizontalAlignment.Stretch }, body = Filling(), banner = Filling(), kind = Filling();
    private readonly RowsView rows = new(Texts.Pulls_Title, "fd.pulls.list");
    private readonly Grid page;
    private PullPageView? open;
    private bool compact;
    private object? face;

    private static ContentControl Filling() => new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch, IsTabStop = false };

    public PullsPageView(AppServices services, GitServices git)
    {
        (this.services, this.git, list) = (services, git, git.Pulls);
        IsTabStop = false;
        kind.Content = KindToggle.Of(services, PageIds.PullRequests);
        header = new ListHeader(kind, Texts.Pulls_Search, list.Search, Controls(), Texts.Pulls_Refresh, () => _ = list.ReloadAsync(), "fd.pulls", () => KindToggle.Items(services, PageIds.PullRequests));
        page = Kit.Stack(0, ("Auto", Kit.Rule("AuHairline")), ("*", Kit.Stack(0, ("Auto", banner), ("*", body)).With(g => { g.MaxWidth = Activity.PageWidth; g.Margin = new Thickness(8, 8, 8, 0); })))
            .With(g => g.Background = Tokens.Brush("Canvas"));
        Content = page;
        title.Content = header;
        rows.Moved += by => { if (list.Move(by, rows.Keys) is { } key) { rows.BringIntoView(key); if (list.Rows.FirstOrDefault(r => r.key == key) is { } r) list.Prefetch(r); } };
        rows.Entered += () => { if (list.Rows.FirstOrDefault(r => r.key == list.SelectedKey) is { } r) Open(r); };
        rows.Scroll.ViewChanged += (_, _) => Scope(rows.Scroll.VerticalOffset > 24);
        var refresh = new KeyboardAccelerator { Key = Windows.System.VirtualKey.R, Modifiers = Windows.System.VirtualKeyModifiers.Control };
        refresh.Invoked += (sender, e) => { if (open is null) _ = list.ReloadAsync(); else _ = open.Page.LoadAsync(); e.Handled = true; };
        KeyboardAccelerators.Add(refresh);
        KeyboardAcceleratorPlacementMode = KeyboardAcceleratorPlacementMode.Hidden;
        void Ask(ForgeAsk ask) => _ = ForgeKit.AskAsync(services, ask);
        this.While(() =>
        {
            list.Changed += Draw;
            list.Asked += Ask;
            list.OpenAsked += Open;
            if (open is null) list.Appear();
            Draw();
        }, () =>
        {
            list.Changed -= Draw;
            list.Asked -= Ask;
            list.OpenAsked -= Open;
            list.Disappear();
        });
        this.Id("fd.pulls");
    }

    public UIElement PageHeader => title;
    public IReadOnlyList<FrameworkElement> TitleBarControls => open is null ? header.TitleBarControls : [title];

    // The page of one

    private void Open(ActivityPullRequest row)
    {
        list.SelectedKey = row.key;
        var model = new PullPage(services, git.Forge, git.Repo, row);
        // The list reads itself again after a write, also while it is not on screen.
        model.Written += () => _ = list.ReloadAsync();
        model.Left += Close;
        open = new PullPageView(services, model, Close);
        Content = open;
        title.Content = Crumb.Of(Texts.Pulls_Title, Texts.Pull_Back, row.projectName, Close, model.OpenRepository);
        open.Focus(FocusState.Programmatic);
    }

    private void Close()
    {
        if (open is null) return;
        open = null;
        Content = page;
        title.Content = header;
        Draw();
        list.Appear();
        rows.Focus(FocusState.Programmatic);
    }

    // The bar

    /// <summary>Once the list is scrolled, the state and the involvement take the place of the switch.</summary>
    private void Scope(bool on)
    {
        if (on == compact) return;
        compact = on;
        kind.Content = on ? Scope() : KindToggle.Of(services, PageIds.PullRequests);
    }

    private FrameworkElement Scope()
    {
        FrameworkElement Pick(string setting, string label, IReadOnlyList<PickerOption> options) => Fields.Picker(list.Setting(setting), options, v => list.Set(setting, v), label, false);
        return new NamedGroup(Kit.Row(6, Kit.Text(Texts.Pulls_Title, 14, "Fg", FontWeights.Medium).Heading(1), Kit.Text("/", 13, "TextDim"),
            Pick("state", Texts.Pulls_ByState, [new("open", Texts.List_Open), new("closed", Texts.List_Closed), new("merged", Texts.List_Merged), new("all", Texts.List_All)]),
            Pick("involvement", Texts.Pulls_ByInvolvement, [new("all", Texts.List_All), new("reviewing", Texts.Pulls_Reviewing), new("authored", Texts.Pulls_Authored)]))).Named(Texts.Pulls_Scope, "fd.pulls.scope");
    }

    private IReadOnlyList<ListControl> Controls() =>
    [
        new("sort", AppIcon.Sort, () => Texts.List_Sort, Texts.List_Sort, () => Texts.Pulls_SortLabel.Fill(("sort", list.SortTitle)), SortItems, MoreValue: () => list.SortTitle),
        new("filters", AppIcon.Filter, () => Texts.List_Filters, Texts.List_Filters, () => Texts.List_Filters, FilterItems, Badge: () => list.FiltersActive),
        new("views", AppIcon.Bookmark, () => Texts.List_Views, Texts.List_Views, () => Texts.Pulls_ViewsLabel, () => ListMenus.Views(services, list), true),
        new("provider", AppIcon.PlugConnected, () => list.ProviderTitle, Texts.Pulls_Provider, () => Texts.Pulls_ProviderLabel.Fill(("provider", list.ProviderTitle)), ProviderItems, true, MoreValue: () => list.ProviderTitle),
    ];

    private List<ActivityMenuItem> SortItems()
    {
        AppIcon[] icons = [AppIcon.CheckList, AppIcon.PersonLock, AppIcon.Clock, AppIcon.CalendarDown, AppIcon.CalendarUp, AppIcon.Maximize, AppIcon.Restore];
        return [.. PullList.Sorts.Select((s, i) => new ActivityMenuItem("sort." + s.Id, s.Title) { Icon = icons[i], Checked = s.Id == list.Setting("sort"), Run = () => list.Set("sort", s.Id) })];
    }

    private List<ActivityMenuItem> ProviderItems() =>
    [
        new("p.all", Texts.List_All) { Icon = AppIcon.PlugConnected, Checked = list.Setting("provider") == "all", Run = () => list.Set("provider", "all") },
        new("p.github", "GitHub") { Icon = AppIcon.PullRequest, Checked = list.Setting("provider") == "github", Run = () => list.Set("provider", "github") },
    ];

    private List<ActivityMenuItem> FilterItems()
    {
        const AppIcon layers = AppIcon.Layers;
        var all = ("all", Texts.List_All, layers);
        List<ActivityMenuItem> items =
        [
            ListMenus.Choice(list, "state", Texts.List_State, AppIcon.PullRequest, [all, ("open", Texts.List_Open, AppIcon.PullRequest), ("closed", Texts.List_Closed, AppIcon.PullClosed), ("merged", Texts.List_Merged, AppIcon.Merge)]),
            ListMenus.Choice(list, "involvement", Texts.List_Involvement, AppIcon.People, [all, ("reviewing", Texts.Pulls_Reviewing, AppIcon.PersonLock), ("authored", Texts.Pulls_Authored, AppIcon.Person)]),
            ListMenus.Choice(list, "draft", Texts.List_Draft, layers, [all, ("draft", Texts.Pulls_DraftsOnly, layers), ("ready", Texts.Pulls_HideDrafts, layers)], true),
            ListMenus.Choice(list, "review", Texts.Pulls_Review, layers, [all, ("CHANGES_REQUESTED", Texts.Pulls_ReviewChanges, layers), ("REVIEW_REQUIRED", Texts.Pulls_ReviewRequired, layers), ("NONE", Texts.Pulls_ReviewNone, layers),
                ("APPROVED", Texts.Pulls_ReviewApproved, layers)], value: list.Setting("review") == "NONE" ? Texts.Pulls_ReviewNoneValue : null),
            ListMenus.Choice(list, "checks", Texts.Pulls_Checks, AppIcon.CheckList, [all, ("passing", Texts.Pulls_ChecksPassing, AppIcon.CheckCircle), ("failing", Texts.Pulls_ChecksFailing, AppIcon.Clear)]),
            ListMenus.Choice(list, "author", Texts.List_Author, AppIcon.Person, [("anyone", Texts.List_Anyone, AppIcon.Person), .. list.Authors.Select(a => (a, a, AppIcon.Person))], true),
            ListMenus.Choice(list, "label", Texts.List_Labels, AppIcon.Tag, [("any", Texts.List_Any, AppIcon.Tag), .. list.Labels.Select(l => (l, l, AppIcon.Tag))]),
            ListMenus.Choice(list, "project", Texts.Pulls_Project, layers, [("all", Texts.List_AllProjects, layers), .. services.Shell.Projects.Select(p => (p.Id, p.Name, layers))], true),
        ];
        if (list.FiltersActive) items.Add(new("f.clear", Texts.List_ClearFilters) { Icon = AppIcon.Clear, SeparatorBefore = true, Run = list.ClearFilters });
        return items;
    }

    // The body

    private void Draw()
    {
        if (open is not null) return;
        header.Draw(list.Loading, list.RefreshTip);
        banner.Content = list.Banner is { } b ? ForgeKit.Banner(b, () => list.Say(null)) : null;
        var now = list.Face;
        if (now == ListFace.Rows)
        {
            rows.Top = list.RefreshError.Length > 0 ? ForgeKit.Stale(Texts.List_Stale.Fill(("error", list.RefreshError)), () => _ = list.ReloadAsync()) : null;
            rows.Set(list.Rows, r => r.key, r => (r with { labels = null!, reviewRequests = null! }, string.Join('\n', r.labels)), Row);
            foreach (var r in list.Rows) if (rows.RowOf(r.key) is PullRow row) row.Set(list.SelectedKey == r.key, list.Swept.Contains(r.key), list.BusyKey == r.key, list.SweepOrigin == r.key);
            rows.SetFoot(list.Foot, list.ShownLimit, Texts.Pulls_Noun, list.More, () => _ = list.ReloadAsync());
        }
        object state = (now, list.Query, list.Error);
        if (Equals(state, face) && now != ListFace.Rows) return;
        face = state;
        if (now == ListFace.Rows) { if (!ReferenceEquals(body.Content, rows)) body.Content = rows; return; }
        Scope(false);
        body.Content = Empty(now);
    }

    private FrameworkElement Empty(ListFace now)
    {
        (string, Action) again = (Texts.List_CheckAgain, () => _ = list.ReloadAsync());
        FrameworkElement Say(string title, string message, (string, Action) action, (string, Action)? secondary = null) =>
            new NamedGroup(Activity.Empty(title, message, Activity.PullRequestDrawing(), action, secondary)).Named(title, "fd.list.empty");
        return now switch
        {
            ListFace.FirstLoad => ForgeKit.Skeleton(),
            ListFace.NoProject => Say(Texts.Pulls_Empty, Texts.Pulls_EmptyText, (Texts.Pulls_AddProject, () => services.Shell.Overlays.Show(OverlayIds.AddProject))),
            ListFace.HostToolMissing => Say(Texts.Pulls_NoGh, Texts.Pulls_NoGhText, again),
            ListFace.Failed => Say(Texts.Pulls_Failed, list.Error, (Texts.Connection_Retry, again.Item2)),
            ListFace.NothingFound => Say(Texts.List_NothingFound.Fill(("query", list.Query.Trim())), Texts.Pulls_NotFoundText, again, (Texts.List_ClearSearch, () => header.Search.Text = "")),
            ListFace.NothingMatches => Say(Texts.Pulls_NoMatch, Texts.List_NothingMatches, again, (Texts.List_ClearFilters, list.ClearFilters)),
            _ => Say(Texts.Pulls_Empty, Texts.Pulls_EmptyText, again),
        };
    }

    private PullRow Row(ActivityPullRequest p) => new(services, list, p, () => Open(p), rows);
}

/// <summary>A pull request of the list. Under the pointer its quick actions take the place of its states.</summary>
internal sealed partial class PullRow : ForgeRow
{
    private readonly PullList list;
    private readonly ActivityPullRequest pull;
    private readonly RowsView rows;
    private readonly StackPanel states;
    private readonly Grid right;
    private readonly FrameworkElement? checks, review;
    private bool busy, origin;

    public PullRow(AppServices services, PullList list, ActivityPullRequest p, Action open, RowsView rows)
        : this(services, list, p, open, rows, new Grid { MinHeight = 40 }, Checks(p), Review(p)) { }

    private PullRow(AppServices services, PullList list, ActivityPullRequest p, Action open, RowsView rows, Grid right, FrameworkElement? checks, FrameworkElement? review)
        : base(Kit.Line(12, ("Auto", ForgeKit.StatusIcon(ForgeKit.Of(Rust.PullStatus(p.state, p.isDraft).status)).With(i => i.VerticalAlignment = VerticalAlignment.Top).Pad(0, 2, 0, 0)),
            ("*", Kit.Column(2, Kit.Text(p.title, 14, "AuFg").With(t => { t.Opacity = 0.94; t.MinHeight = 20; }).Tip(p.title),
                new MetaLine(services, p.projectName, p.number, p.author, p.updatedAt, p.labels).Tip(Texts.Pulls_Branches.Fill(("head", p.headRef), ("base", p.baseRef))))), ("Auto", right)),
            Texts.List_Row.Fill(("title", p.title), ("number", p.number), ("project", p.projectName)), "fd.pulls.row." + p.key, open,
            () => Menu(services, p), () => list.Prefetch(p))
    {
        (this.list, pull, this.rows, this.right, this.checks, this.review) = (list, p, rows, right, checks, review);
        states = Kit.Row(6, checks, review, ForgeKit.Lines(p.additions, p.deletions, minus: "\u2212", opacity: 0.85).With(l => l.VerticalAlignment = VerticalAlignment.Center).Tip(Texts.Pulls_Lines.Fill(("added", p.additions), ("removed", p.deletions))));
        states.HorizontalAlignment = HorizontalAlignment.Right;
        HoverChanged += _ => Draw();
        SizeChanged += (_, e) =>
        {
            checks?.Shown(e.NewSize.Width >= 500);
            review?.Shown(e.NewSize.Width >= 640);
        };
        Draw();
    }

    public void Set(bool selected, bool danger, bool busy, bool origin)
    {
        Set(selected, danger);
        if (busy == this.busy && origin == this.origin) return;
        (this.busy, this.origin) = (busy, origin);
        Draw();
    }

    private void Draw()
    {
        // The button that is held during a sweep must stay.
        if (origin && right.Children.Count > 0) return;
        right.Children.Clear();
        var speed = PullList.SpeedOf(pull);
        if (busy) right.Children.Add(ForgeKit.Ring());
        else if (Hover && speed.Count > 0) right.Children.Add(Kit.Row(4, [.. speed.Select(Button)]).With(r => r.VerticalAlignment = VerticalAlignment.Center));
        else right.Children.Add(states);
    }

    private SoftButton Button(PullSpeed speed)
    {
        var n = ("number", (object)pull.number);
        var (title, icon) = speed switch
        {
            PullSpeed.Merge => (Texts.Pulls_MergeOne.Fill(n), AppIcon.Merge), PullSpeed.Close => (Texts.Pulls_CloseOne.Fill(n), AppIcon.Clear),
            PullSpeed.Ready => (Texts.Pull_Ready, AppIcon.Check), _ => (Texts.Pull_Reopen, AppIcon.Refresh),
        };
        var swept = false;
        var b = ForgeKit.Chrome(title, () => { if (swept) swept = false; else _ = list.SpeedAsync(pull, speed); }, icon, speed == PullSpeed.Close ? Texts.Pulls_CloseTip : title);
        if (speed == PullSpeed.Close) Sweeps(b, () => swept = true);
        return b;
    }

    /// <summary>Held on Close and moved over the rows beside: all of them are marked, and closed when it is released.</summary>
    private void Sweeps(SoftButton b, Action swept)
    {
        Windows.Foundation.Point? from = null;
        var moving = false;
        b.AddHandler(PointerPressedEvent, new PointerEventHandler((_, e) => { if (e.Pointer.PointerDeviceType != PointerDeviceType.Touch) from = e.GetCurrentPoint(rows.Rows).Position; }), true);
        b.AddHandler(PointerMovedEvent, new PointerEventHandler((_, e) =>
        {
            if (from is not { } start) return;
            var at = e.GetCurrentPoint(rows.Rows).Position;
            if (!moving && Math.Abs(at.Y - start.Y) < 6 && Math.Abs(at.X - start.X) < 6) return;
            moving = true;
            list.Sweep(pull.key, rows.At(at.Y) ?? pull.key);
        }), true);
        void End(bool cancelled)
        {
            if (moving && list.EndSweep(cancelled)) swept();
            (from, moving, origin) = (null, false, false);
            Draw();
        }
        b.AddHandler(PointerReleasedEvent, new PointerEventHandler((_, _) => End(false)), true);
        b.AddHandler(PointerCanceledEvent, new PointerEventHandler((_, _) => End(true)), true);
    }

    private static List<ActivityMenuItem> Menu(AppServices services, ActivityPullRequest p) =>
    [
        new("open", Texts.List_OpenOnGitHub) { Icon = AppIcon.Open, Run = () => services.OpenLink(p.url) },
        new("copy", Texts.List_CopyLink) { Icon = AppIcon.Link, Run = () => services.Copy(p.url, "") },
        new("checkout", Texts.Pulls_CopyCheckout) { Icon = AppIcon.Terminal, Run = () => services.Copy($"gh pr checkout {p.number}", "") },
    ];

    private static FrameworkElement? Checks(ActivityPullRequest p) => p.checks switch
    {
        "passing" => ForgeKit.StateChip(AppIcon.Check, Texts.Pulls_Checks, Tokens.Brush("Done"), Texts.Pulls_ChecksPassingTip),
        "failing" => ForgeKit.StateChip(AppIcon.Clear, Texts.Pulls_ChecksFailing, Tokens.Brush("Removed"), Texts.Pulls_ChecksFailingTip),
        "pending" => ForgeKit.StateChip(AppIcon.Clock, Texts.Pulls_Pending, Tokens.Fixed(ForgeKit.Yellow), Texts.Pulls_ChecksRunningTip),
        _ => null,
    };

    private static FrameworkElement? Review(ActivityPullRequest p) => p.isDraft ? null : p.reviewDecision switch
    {
        "APPROVED" => ForgeKit.StateChip(AppIcon.CheckCircle, Texts.Pulls_ReviewApproved, Tokens.Brush("Done")),
        "CHANGES_REQUESTED" => ForgeKit.StateChip(AppIcon.Error, Texts.Pulls_Changes, Tokens.Brush("Removed"), Texts.Pulls_ReviewChanges),
        "REVIEW_REQUIRED" => ForgeKit.StateChip(AppIcon.Person, Texts.Pulls_Review, Tokens.Fixed(ForgeKit.Yellow), Texts.Pulls_ReviewRequired),
        _ => null,
    };
}

/// <summary>"‹ Back to pull requests / Project", on the line of the title (ActivityBreadcrumb).</summary>
internal static class Crumb
{
    public static FrameworkElement Of(string title, string back, string project, Action close, Action? repository)
    {
        UIElement place = Kit.Row(6, new ProjectBadge { ProjectName = project, Size = 14, VerticalAlignment = VerticalAlignment.Center }, ForgeKit.Small(project));
        if (repository is not null) place = new SoftButton { MinHeight = 24, Padding = new Thickness(4, 0, 4, 0), Content = place }.Colors(null, "AuFgHover").Does(repository).Tip(Texts.Pull_OpenRepository).Named(Texts.Pull_OpenRepository, "fd.crumb.repository");
        var leave = new SoftButton { MinHeight = 24, Padding = new Thickness(4, 0, 6, 0), Content = Kit.Row(4, Kit.Icon(AppIcon.Previous, 12, "AuMuted"), ForgeKit.Small(back)) }.Colors(null, "AuFgHover").Does(close).Tip($"{back} (Alt+Left)").Named(back, "fd.crumb.back");
        return Kit.Row(6, Kit.Text(title, 14, "Fg", FontWeights.Medium).Heading(1).Id("fd.page.title"), leave, Kit.Text("/", 12, "TextDim"), place);
    }
}
