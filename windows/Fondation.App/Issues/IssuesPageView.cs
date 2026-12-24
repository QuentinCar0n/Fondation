using Fondation.App.Controls;
using Fondation.App.Git;
using Fondation.App.GitViews;
using Fondation.App.Issues;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using uniffi.fondation_client_core;
using Windows.System;

namespace Fondation.App.IssueViews;

/// <summary>The issues of every project, and the page of the one that is open.</summary>
internal sealed partial class IssuesPageView : UserControl, ITitleBarContent, IPageHeader
{
    private readonly AppServices services;
    private readonly ForgeModel forge;
    private readonly IssueList list;
    private readonly ListHeader header;
    private readonly ContentControl title = Filling(), body = Filling();
    private readonly RowsView rows = new(Texts.Issues_Title, "fd.issues.list");
    private readonly Grid page;
    private IssuePageView? open;
    private object? face;

    private static ContentControl Filling() => new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch, HorizontalAlignment = HorizontalAlignment.Stretch, IsTabStop = false };

    public IssuesPageView(AppServices services, ForgeModel forge, IssueList list)
    {
        (this.services, this.forge, this.list) = (services, forge, list);
        IsTabStop = false;
        header = new ListHeader(KindToggle.Of(services, PageIds.Issues), Texts.Issues_Search, list.Search, Controls(), Texts.Issues_Refresh, () => _ = list.ReloadAsync(), "fd.issues", () => KindToggle.Items(services, PageIds.Issues));
        page = Kit.Stack(0, ("Auto", Kit.Rule("AuHairline")), ("*", body.With(b => { b.MaxWidth = Activity.PageWidth; b.Margin = new Thickness(8, 8, 8, 0); }))).With(g => g.Background = Tokens.Brush("Canvas"));
        Content = page;
        title.Content = header;
        rows.Moved += by => { if (list.Move(by, rows.Keys) is { } key) { rows.BringIntoView(key); if (list.Rows.FirstOrDefault(r => r.key == key) is { } r) list.Prefetch(r); } };
        rows.Entered += () => { if (list.Rows.FirstOrDefault(r => r.key == list.SelectedKey) is { } r) Open(r); };
        var refresh = new KeyboardAccelerator { Key = VirtualKey.R, Modifiers = VirtualKeyModifiers.Control };
        refresh.Invoked += (sender, e) => { if (open is null) _ = list.ReloadAsync(); else _ = open.Page.LoadAsync(); e.Handled = true; };
        KeyboardAccelerators.Add(refresh);
        KeyboardAcceleratorPlacementMode = KeyboardAcceleratorPlacementMode.Hidden;
        this.While(() =>
        {
            list.Changed += Draw;
            list.OpenAsked += Open;
            if (open is null) list.Appear();
            Draw();
        }, () =>
        {
            list.Changed -= Draw;
            list.OpenAsked -= Open;
            list.Disappear();
        });
        this.Id("fd.issues");
    }

    public UIElement PageHeader => title;
    public IReadOnlyList<FrameworkElement> TitleBarControls => open is null ? header.TitleBarControls : [title];

    private void Open(ActivityIssue row)
    {
        list.SelectedKey = row.key;
        var model = new IssuePage(services, forge, row);
        model.Written += () => _ = list.ReloadAsync();
        open = new IssuePageView(services, model, Close);
        Content = open;
        title.Content = Crumb.Of(Texts.Issues_Title, Texts.Issue_Back, row.projectName, Close, null);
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

    private IReadOnlyList<ListControl> Controls() =>
    [
        new("sort", AppIcon.Sort, () => Texts.List_Sort, Texts.List_Sort, () => Texts.Issues_SortLabel.Fill(("sort", list.SortTitle)), SortItems, MoreValue: () => list.SortTitle),
        new("filters", AppIcon.Filter, () => Texts.List_Filters, Texts.List_Filters, () => Texts.List_Filters, FilterItems, Badge: () => list.FiltersActive),
        new("views", AppIcon.Bookmark, () => Texts.List_Views, Texts.List_Views, () => Texts.Issues_ViewsLabel, () => ListMenus.Views(services, list), true),
        // One tracker only: the menu says so and does nothing, as on the Mac.
        new("tracker", AppIcon.PlugConnected, () => Texts.List_All, Texts.Issues_Tracker, () => Texts.Issues_TrackerLabel.Fill(("tracker", Texts.List_All)),
            () => [new("t.all", Texts.List_All) { Icon = AppIcon.PlugConnected, Checked = true }, new("t.github", "GitHub") { Icon = AppIcon.IssueOpen }], true, MoreValue: () => Texts.List_All),
    ];

    private List<ActivityMenuItem> SortItems() =>
        [.. IssueList.Sorts.Select((s, i) => new ActivityMenuItem("sort." + s.Id, s.Title) { Icon = i == 0 ? AppIcon.Clock : AppIcon.CalendarDown, Checked = (list.Setting("sort") == "newest") == (s.Id == "newest"), Run = () => list.Set("sort", s.Id) })];

    private List<ActivityMenuItem> FilterItems()
    {
        List<ActivityMenuItem> items =
        [
            ListMenus.Choice(list, "state", Texts.List_State, AppIcon.IssueOpen, [("open", Texts.List_Open, AppIcon.IssueOpen), ("closed", Texts.List_Closed, AppIcon.CheckCircle), ("all", Texts.List_All, AppIcon.Layers)]),
            ListMenus.Choice(list, "involvement", Texts.List_Involvement, AppIcon.People, [("all", Texts.List_All, AppIcon.Layers), ("assigned", Texts.Issues_AssignedToMe, AppIcon.Account), ("authored", Texts.Issues_OpenedByMe, AppIcon.Person), ("mentioned", Texts.Issues_MentioningMe, AppIcon.People)]),
            ListMenus.Choice(list, "project", Texts.Issues_Projects, AppIcon.Folder, [("all", Texts.List_AllProjects, AppIcon.Folder), .. services.Shell.Projects.Select(p => (p.Id, p.Name, AppIcon.Folder))]),
            ListMenus.Choice(list, "label", Texts.List_Labels, AppIcon.Tag, [("any", Texts.List_Any, AppIcon.Tag), .. list.Labels.Select(l => (l, l, AppIcon.Tag))], true),
            ListMenus.Choice(list, "author", Texts.List_Author, AppIcon.Account, [("anyone", Texts.List_Anyone, AppIcon.Account), .. list.Authors.Select(a => (a, a, AppIcon.Account))]),
        ];
        if (list.FiltersActive) items.Add(new("f.clear", Texts.List_ClearFilters) { Icon = AppIcon.Clear, SeparatorBefore = true, Run = list.ClearFilters });
        return items;
    }

    // The body

    private void Draw()
    {
        if (open is not null) return;
        header.Draw(list.Loading, list.RefreshTip);
        var now = list.Face;
        if (now == ListFace.Rows)
        {
            rows.Top = list.RefreshError.Length > 0 ? ForgeKit.Stale(Texts.List_Stale.Fill(("error", list.RefreshError)), () => _ = list.ReloadAsync()) : null;
            rows.Set(list.Rows, r => r.key, r => (r.title, r.state, r.author, r.updatedAt, string.Join('\n', r.labels)), Row);
            foreach (var r in list.Rows) (rows.RowOf(r.key) as ForgeRow)?.Set(list.SelectedKey == r.key, false);
            rows.SetFoot(list.Foot, list.ShownLimit, Texts.Issues_Noun, list.More, () => _ = list.ReloadAsync());
        }
        object state = (now, list.Query, list.Error);
        if (Equals(state, face) && now != ListFace.Rows) return;
        face = state;
        if (now == ListFace.Rows) { if (!ReferenceEquals(body.Content, rows)) body.Content = rows; }
        else body.Content = Empty(now);
    }

    private FrameworkElement Empty(ListFace now)
    {
        (string, Action) again = (Texts.List_CheckAgain, () => _ = list.ReloadAsync());
        FrameworkElement Say(string title, string message, (string, Action)? action = null, (string, Action)? secondary = null) =>
            new NamedGroup(Activity.Empty(title, message, Activity.StackedIcon(AppIcon.IssueOpen), action, secondary)).Named(title, "fd.list.empty");
        return now switch
        {
            ListFace.FirstLoad => ForgeKit.Skeleton(),
            ListFace.AllHidden => Say(Texts.Issues_AllHidden, "", (Texts.Issues_ShowAll, list.ShowAll)),
            ListFace.NoProject => Say(Texts.Issues_NoTrackers, Texts.Issues_NoTrackersText, (Texts.Pulls_AddProject, () => services.Shell.Overlays.Show(OverlayIds.AddProject))),
            ListFace.Failed => Say(Texts.Issues_Failed, list.Error, (Texts.Connection_Retry, again.Item2)),
            ListFace.NothingFound => Say(Texts.List_NothingFound.Fill(("query", list.Query.Trim())), Texts.Issues_NotFoundText, again, (Texts.List_ClearSearch, () => header.Search.Text = "")),
            ListFace.NothingMatches => Say(Texts.Issues_NoMatch, Texts.List_NothingMatches, again, (Texts.List_ClearFilters, list.ClearFilters)),
            _ => Say(Texts.Issues_Empty, Texts.Issues_EmptyText, again),
        };
    }

    private ForgeRow Row(ActivityIssue i)
    {
        var content = Kit.Line(12, ("Auto", ForgeKit.StatusIcon(ForgeKit.OfIssue(i.state.Equals("OPEN", StringComparison.OrdinalIgnoreCase))).With(x => x.VerticalAlignment = VerticalAlignment.Top).Pad(0, 2, 0, 0)),
            ("*", Kit.Column(2, Kit.Text(i.title, 14, "AuFg").With(t => { t.Opacity = 0.94; t.MinHeight = 20; }).Tip(i.title), new MetaLine(services, i.projectName, i.number, i.author, i.updatedAt, i.labels))));
        return new ForgeRow(content, Texts.List_Row.Fill(("title", i.title), ("number", i.number), ("project", i.projectName)), "fd.issues.row." + i.key, () => Open(i), () =>
        [
            new("open", Texts.List_OpenOnGitHub) { Icon = AppIcon.Open, Run = () => services.OpenLink(i.url) },
            new("copy", Texts.List_CopyLink) { Icon = AppIcon.Link, Run = () => services.Copy(i.url, "") },
            new("start", Texts.Issues_StartThread) { Icon = AppIcon.AddChat, Run = () => _ = IssueList.StartThreadAsync(services, forge, i.projectId, i.number, i.title, i.url) },
            new("hide", Texts.Issues_Hide.Fill(("project", i.projectName))) { Icon = AppIcon.EyeOff, SeparatorBefore = true, Run = () => list.Hide(i.projectId) },
        ], () => list.Prefetch(i));
    }
}

/// <summary>The page of an issue (IssueDetailPage).</summary>
internal sealed partial class IssuePageView : UserControl
{
    private readonly AppServices services;
    private readonly List<Part> parts;
    private readonly TextBox field;
    private readonly ContentControl body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch, IsTabStop = false };
    private readonly ScrollViewer content;
    private SoftButton? labels;
    private bool editingTitle, editingBody;

    public IssuePageView(AppServices services, IssuePage page, Action close)
    {
        this.services = services;
        Page = page;
        IsTabStop = true;
        UseSystemFocusVisuals = false;
        field = ForgeKit.Editor("", Texts.Pull_CommentPlaceholder, Texts.Pull_CommentPlaceholder, 90, 200).Id("fd.issue.composer");
        var foot = new Part(() => (page.Detail?.isOpen, page.HasAudiences, page.Internal, page.Closes, page.CanComment), Foot);
        field.TextChanged += (_, _) => { page.Text = field.Lines(); foot.Refresh(); };
        field.OnCtrlEnter(() => _ = page.SubmitAsync());
        Part ring = new(() => page.Loading || page.Busy, () => page.Loading || page.Busy ? ForgeKit.Ring().With(r => { r.HorizontalAlignment = HorizontalAlignment.Right; r.VerticalAlignment = VerticalAlignment.Top; }) : null),
            title = new(() => (page.Title, editingTitle), Title), meta = new(() => (page.Detail, page.Busy), Meta), banner = new(() => page.Banner, () => page.Banner is { } b ? ForgeKit.Banner(b, () => page.Say(null)) : null),
            description = new(() => (page.Detail?.body, editingBody), Description), activity = new(() => (page.Detail, page.Comments.Count, page.LoadingOlder, page.HasOlder), Comments), label = new(() => page.Detail, Labels), people = new(() => page.Detail, Assignees),
            pulls = new(() => page.Pulls, Pulls), threads = new(() => (Page.Detail is null) + string.Join(',', page.Threads.Select(t => $"{t.id}{t.title}{page.IsLinked(t.id)}")) + page.OpenThread, Threads), closedAs = new(() => page.Detail, ClosedAs);
        parts = [ring, title, meta, banner, description, activity, foot, label, people, pulls, threads, closedAs];
        content = new ScrollViewer { IsTabStop = false, Content = Kit.Line(28, ("*", Kit.Column(20, description, activity, Kit.Column(8, field, foot))), ("240", Kit.Column(20, label, people, pulls, threads, closedAs))).With(g => { g.MaxWidth = 1100; g.Padding = new Thickness(24); }) }.Id("fd.issue.content");
        Content = Kit.Stack(0, ("Auto", Kit.Rule("AuHairline")), ("*", Kit.Stack(0, ("Auto", new Grid { Padding = new Thickness(24, 24, 24, 12), Children = { Kit.Column(10, title, meta), ring } }), ("Auto", banner), ("Auto", Kit.Rule("AuHairline", 24)), ("*", body))
            .With(g => g.MaxWidth = Activity.PageWidth + 48))).With(g => g.Background = Tokens.Brush("Canvas"));
        this.Named(page.Title, "fd.issue");
        KeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Escape) return;
            if (editingTitle) { editingTitle = false; Draw(); Focus(FocusState.Programmatic); }
            else if (e.OriginalSource is TextBox) Focus(FocusState.Programmatic);
            else close();
            e.Handled = true;
        };
        void Ask(ForgeAsk ask) => _ = ForgeKit.AskAsync(services, ask);
        IDisposable? back = null;
        this.While(() =>
        {
            back = services.Commands.Handle("navigation.back", close);
            page.Changed += Draw;
            page.Asked += Ask;
            page.Forge.LinksChanged += Draw;
            if (page.Detail is null) _ = page.LoadAsync();
            Draw();
        }, () => { back?.Dispose(); page.Changed -= Draw; page.Asked -= Ask; page.Forge.LinksChanged -= Draw; });
    }

    public IssuePage Page { get; }

    private void Draw()
    {
        if (field.Lines() != Page.Text) field.Text = Page.Text;
        foreach (var p in parts) p.Refresh();
        if (Page.Detail is not null) { if (!ReferenceEquals(body.Content, content)) body.Content = content; }
        else if (Page.Error.Length > 0) body.Content = new NamedGroup(new EmptyState(Texts.Issue_LoadFailed, Page.Error, AppIcon.Warning, action: (Texts.Connection_Retry, () => _ = Page.LoadAsync()))).Named(Texts.Issue_LoadFailed, "fd.issue.failed");
        else if (body.Content is null) body.Content = new NamedGroup(Kit.Column(8, ForgeKit.Ring().With(r => r.HorizontalAlignment = HorizontalAlignment.Center), ForgeKit.Small(Texts.Issue_Loading)).With(c => { c.HorizontalAlignment = HorizontalAlignment.Center; c.VerticalAlignment = VerticalAlignment.Center; })).Named(Texts.Issue_Loading);
    }

    private void EditTitle() { editingTitle = true; Draw(); }

    private UIElement Title()
    {
        if (!editingTitle) return new WrapRow(8).With(w =>
        {
            w.Children.Add(Kit.Text(Page.Title, 20, "AuFg", FontWeights.SemiBold, wrap: true).With(t => t.IsTextSelectionEnabled = true).Heading(1).Id("fd.issue.title"));
            w.Children.Add(Kit.Text($"#{Page.Number}", 20, "AuMuted"));
            w.Children.Add(ForgeKit.Tiny(AppIcon.Edit, Texts.Pull_EditTitle, EditTitle).Id("fd.issue.editTitle"));
        }).Pad(0, 0, 28, 0);
        var box = Fields.Text(Page.Title, Texts.CreatePull_TitlePlaceholder, double.NaN, height: 32).Id("fd.issue.title.field");
        box.FontSize = 15;
        async Task Save() { if (await Page.SaveTitleAsync(box.Text)) { editingTitle = false; Draw(); } }
        var save = SoftButton.Action(Texts.Pull_Save, () => _ = Save(), true).Id("fd.issue.title.save");
        box.TextChanged += (_, _) => save.IsEnabled = box.Text.Trim().Length > 0 && !Page.Busy;
        box.KeyDown += (_, e) => { if (e.Key == VirtualKey.Enter) { _ = Save(); e.Handled = true; } };
        box.Loaded += (_, _) => { box.Focus(FocusState.Programmatic); box.SelectAll(); };
        return Kit.Line(8, ("*", box), ("Auto", save), ("Auto", SoftButton.Action(Texts.Setting_Cancel, () => { editingTitle = false; Draw(); })));
    }

    private UIElement Meta()
    {
        var (icon, label, ink) = ForgeKit.OfIssue(Page.IsOpen);
        var state = new SoftButton
        {
            MinHeight = 22, CornerRadius = new CornerRadius(11), Padding = new Thickness(0),
            Content = new Grid { Children = { new Border { Background = ink, Opacity = 0.14, CornerRadius = new CornerRadius(11) }, Kit.Row(4, ForgeKit.Mark(icon, 12, ink), Kit.Text(label, 11.5, weight: FontWeights.SemiBold).Ink(ink), ForgeKit.Mark(AppIcon.Expand, 9, ink)).Pad(8, 3, 8, 3) } },
        }.Colors(null, "AuFgHover").Tip(Texts.Issue_State).Named($"{Texts.Issue_State}: {label}", "fd.issue.state");
        state.Does(() => Activity.ShowMenu(state, Page.IsOpen
            ? [new("close.completed", Texts.Issue_CloseCompleted) { Run = () => Page.AskClose(true) }, new("close.notPlanned", Texts.Issue_CloseNotPlanned) { Run = () => Page.AskClose(false) }]
            : [new("reopen", Texts.Issue_ReopenAsk) { Run = Page.AskReopen }]));
        var opened = Page.OpenedMs is { } ms ? Texts.Issue_OpenedAgo.Fill(("time", Rust.RelativeAge(ms, ThreadBannersViewModel.Now))) : "";
        var left = new WrapRow(6);
        foreach (var e in new UIElement[] { state, Kit.Text(Page.Author, 12, "AuFg", FontWeights.Medium), ForgeKit.Small(opened).Tip(ForgeKit.Moment(services, Page.Detail?.createdAt ?? Page.Row.updatedAt)) }) left.Children.Add(e);
        var more = ForgeKit.Header(Texts.Issue_More, () => { }, AppIcon.More).Id("fd.issue.more");
        more.Does(() => Activity.ShowMenu(more,
        [
            new("more.title", Texts.Pull_EditTitle) { Icon = AppIcon.Edit, Run = EditTitle }, new("more.labels", Texts.Issue_ChangeLabelsAsk) { Icon = AppIcon.Tag, Disabled = !Page.CanTriage, Run = () => PickLabels(labels ?? more) },
            new("more.link", Texts.List_CopyLink) { Icon = AppIcon.Link, Run = Page.CopyLink },
        ], true));
        var right = new WrapRow(6);
        foreach (var b in new[] { ForgeKit.Header(Texts.Issues_StartThread, () => _ = Page.StartThreadAsync(), AppIcon.AddChat, true).Id("fd.issue.start"), ForgeKit.Header(Texts.Issue_Refresh, () => _ = Page.LoadAsync(), AppIcon.Refresh).Id("fd.issue.refresh"),
            ForgeKit.Header(Texts.List_OpenOnGitHub, Page.Open, AppIcon.Open).Id("fd.issue.open"), more }) right.Children.Add(b);
        // Side by side when there is room, else one above the other.
        var line = new WrapRow(8) { Children = { left, right } };
        line.IsHitTestVisible = !Page.Busy;
        line.Opacity = Page.Busy ? 0.6 : 1;
        return line;
    }

    private UIElement? Description()
    {
        if (Page.Detail is not { } d) return null;
        if (!editingBody) return ForgeKit.Section(Texts.Pull_Description, "", ForgeKit.Text(services, d.body.Trim().Length == 0 ? Texts.Pull_NoDescription : d.body), ForgeKit.Link(Texts.Pull_EditDescription, () => { editingBody = true; Draw(); }).Id("fd.issue.editBody"));
        var box = ForgeKit.Editor(d.body, "", Texts.Pull_Description, 120, 280).Id("fd.issue.body.field");
        async Task Save() { if (await Page.SaveBodyAsync(box.Lines())) { editingBody = false; Draw(); } }
        box.Loaded += (_, _) => box.Focus(FocusState.Programmatic);
        return ForgeKit.Section(Texts.Pull_Description, "", box, Kit.Row(8, SoftButton.Action(Texts.Setting_Cancel, () => { editingBody = false; Draw(); }), SoftButton.Action(Texts.Pull_Save, () => _ = Save(), true).Id("fd.issue.body.save")).With(r => r.HorizontalAlignment = HorizontalAlignment.Right));
    }

    private UIElement? Comments()
    {
        if (Page.Detail is not { } d) return null;
        var none = d.commentsUnavailable == true ? Texts.Issue_CommentsUnavailable : d.comments.Count == 0 ? Texts.Pull_NoComments : "";
        return ForgeKit.Section(Texts.Issue_Activity, Page.Count, [none.Length > 0 ? ForgeKit.Small(none, "TextDim") : null,
            Page.HasOlder ? ForgeKit.Link(Page.LoadingOlder ? Texts.Issue_LoadingMore : Texts.Issue_LoadMore, () => _ = Page.LoadOlderAsync(), enabled: !Page.LoadingOlder).Id("fd.issue.older") : null,
            .. Page.Comments.Select(c => CommentParts.Card(services, c.author, c.createdAt, c.body, c.url, c.isInternal ? Kit.Text(Texts.Issue_Internal, 11, "TextDim") : null)), d.isOpen ? null : Closed(d)]);
    }

    private UIElement Closed(ForgeIssue d)
    {
        var ink = Tokens.Fixed(ForgeKit.Merged);
        var age = d.closedAt is { } at && ForgeKit.Age(at) is { Length: > 0 } a ? Texts.Pull_Ago.Fill(("time", a)) : "";
        return Kit.Row(6, ForgeKit.Mark(d.stateReason == "NOT_PLANNED" ? AppIcon.Stop : AppIcon.CheckCircle, 13, ink), ForgeKit.Small(Rust.IssueClosedText(d.stateReason)), ForgeKit.Small(age, "TextDim")).Id("fd.issue.closed");
    }

    private UIElement? Foot()
    {
        if (Page.Detail is not { } d) return null;
        var send = SoftButton.Action(Texts.Pull_Comment, () => _ = Page.SubmitAsync(), true).Tip("Ctrl+Enter").Id("fd.issue.comment");
        send.IsEnabled = Page.CanComment;
        return Kit.Line(10, ("Auto", Page.HasAudiences ? Fields.Picker(Page.Internal ? "internal" : "public", [new("public", Texts.Issue_Public), new("internal", Texts.Issue_Internal)], v => services.Post(() => Page.Internal = v == "internal"), Texts.Issue_Audience, false).Id("fd.issue.audience") : null),
            ("*", d.isOpen ? ForgeKit.Check(Texts.Issue_Closes, Page.Closes, on => Page.Closes = on).Id("fd.issue.closes") : new Border()), ("Auto", send));
    }

    private void PickLabels(FrameworkElement at) => LabelPicker.Show(at, Page.Detail?.labels ?? [], Page.LabelsAsync, () => Page.LabelsError, next => _ = Page.ChangeLabelsAsync(next), true);

    private UIElement? Labels()
    {
        if (Page.Detail is not { } d) return null;
        var change = labels = ForgeKit.Link(Texts.Issue_ChangeLabelsAsk, () => { }, enabled: Page.CanTriage).Id("fd.issue.changeLabels");
        change.Does(() => PickLabels(change));
        return ForgeKit.Section(Texts.List_Labels, "", d.labels.Count == 0 ? ForgeKit.Small(Texts.Pull_NoneYet, "TextDim") : ForgeKit.LabelFlow(d.labels), change, Page.CanTriage ? null : Kit.Text(Texts.Issue_LabelsNeedTriage, 11, "TextDim", wrap: true));
    }

    private UIElement? Assignees()
    {
        if (Page.Detail is not { } d) return null;
        var change = ForgeKit.Link(Texts.Issue_ChangeAssignees, () => { }).Id("fd.issue.changeAssignees");
        change.Does(() => PickPeople(change, d));
        return ForgeKit.Section(Texts.Issue_Assignees, "", [d.assignees.Count == 0 ? ForgeKit.Small(Texts.Issue_NoAssignee, "TextDim") : null, .. d.assignees.Select(a => Kit.Row(6, Kit.Icon(AppIcon.Account, 14, "AuMuted"), ForgeKit.Small(a, "AuFg"))), change]);
    }

    private void PickPeople(FrameworkElement at, ForgeIssue d)
    {
        Flyout? menu = null;
        IReadOnlyList<string> known = [];
        var chosen = d.assignees.ToHashSet();
        var search = Fields.Text("", Texts.Issue_SearchPeople, double.NaN).Id("fd.people.field");
        var list = Kit.Column(4);
        var more = Kit.Text(Texts.Pull_MorePeople, 11, "AuMuted", wrap: true).Shown(false);
        void Assign()
        {
            if (search.Text.Trim() is not { Length: > 0 } name) return;
            chosen.Add(name);
            search.Text = "";
        }
        void Fill()
        {
            list.Children.Clear();
            var q = search.Text.Trim();
            var all = Page.Candidates(known).Union(chosen).Order(StringComparer.Ordinal).Where(p => p.Contains(q, StringComparison.OrdinalIgnoreCase)).ToList();
            foreach (var p in all) list.Children.Add(ForgeKit.Check(p, chosen.Contains(p), on => { if (on) chosen.Add(p); else chosen.Remove(p); }));
            if (all.Count == 0 && q.Length > 0) list.Children.Add(ForgeKit.Link(Texts.Issue_Assign.Fill(("name", q)), Assign));
        }
        search.TextChanged += (_, _) => Fill();
        search.KeyDown += (_, e) => { if (e.Key == VirtualKey.Enter) { Assign(); e.Handled = true; } };
        Fill();
        menu = ForgeKit.Popover(at, Kit.Column(8, Kit.Text(Texts.Issue_ChangeAssignees, 12, "Fg", FontWeights.SemiBold), search, new ScrollViewer { Content = list, MaxHeight = 240 }, more,
            Kit.Row(6, SoftButton.Action(Texts.Setting_Cancel, () => menu?.Hide(), height: 24), SoftButton.Action(Texts.Pull_Apply, () => { menu?.Hide(); _ = Page.ChangeAssigneesAsync(chosen); }, true, height: 24).Id("fd.people.ok")).With(r => r.HorizontalAlignment = HorizontalAlignment.Right)), 236);
        _ = Read();
        async Task Read()
        {
            known = await Page.PeopleAsync();
            more.Shown(known.Count >= 100);
            Fill();
        }
    }

    private UIElement? Pulls() => Page.Detail is null ? null : ForgeKit.Section(Texts.Issue_LinkedPulls, Page.Pulls.Count == 0 ? "" : $"{Page.Pulls.Count}", [Page.Pulls.Count == 0 ? ForgeKit.Small(Texts.Pull_NoneYet, "TextDim") : null, .. Page.Pulls.Select(p =>
    {
        var name = Texts.Pull_OpenTip.Fill(("number", p.number));
        return SoftButton.OfRow(Kit.Line(6, ("Auto", ForgeKit.Mark(AppIcon.PullRequest, 13, Tokens.Brush("Done"))), ("Auto", ForgeKit.Small($"#{p.number}")), ("*", ForgeKit.Small(p.title, "AuFg"))), () => Page.OpenLink(p.url), 24, 5).Tip(name).Named(name);
    })]);

    private UIElement? Threads()
    {
        if (Page.Detail is null) return null;
        var (all, linked) = (Page.Threads, Page.Linked);
        var here = Page.OpenThread is { } id ? ForgeKit.Link(Texts.Issue_LinkThis, () => Page.Link(id, true)).Id("fd.issue.linkThis") : null;
        var note = linked.Count > 1 ? ForgeKit.Small(Texts.Issue_LinkedFrom.Fill(("count", linked.Count)), "TextDim") : null;
        return ThreadLinks.Section(Texts.Issue_Threads, linked, [.. all.Where(t => !Page.IsLinked(t.id))], all.Count > 0, Texts.Issue_Unlink, Texts.Issue_LinkTip, note is null && here is null ? null : Kit.Column(4, note, here), Page.Link, services.Shell.Open);
    }

    private UIElement? ClosedAs() => Page.Detail is not { isOpen: false, stateReason: { Length: > 0 } reason } ? null
        : ForgeKit.Section(Texts.Issue_ClosedAs, "", ForgeKit.Small(reason == "NOT_PLANNED" ? Texts.Issue_NotPlanned : System.Globalization.CultureInfo.InvariantCulture.TextInfo.ToTitleCase(reason.ToLowerInvariant())));
}
