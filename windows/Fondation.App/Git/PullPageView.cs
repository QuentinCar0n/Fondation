using Fondation.App.Controls;
using Fondation.App.Git;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;
using Windows.System;

namespace Fondation.App.GitViews;

/// <summary>The page of a pull request (PullRequestDetailPage): title, states, actions, and four tabs.</summary>
internal sealed partial class PullPageView : UserControl
{
    private readonly AppServices services;
    private readonly List<Part> parts;
    private readonly ContentControl body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch, IsTabStop = false };
    private readonly PullSummary summary;
    private PullCodeView? code;
    private PullTimeline? timeline;
    private PullGuideView? guide;
    private CancellationTokenSource? watch;
    private bool editing;
    private bool maintainers = true;

    public PullPageView(AppServices services, PullPage page, Action close)
    {
        this.services = services;
        Page = page;
        IsTabStop = true;
        UseSystemFocusVisuals = false;
        summary = new PullSummary(services, page);
        var title = new Part(() => (page.Title, editing), Title);
        var meta = new Part(() => (page.Detail, page.Stack, page.StackState, page.Status), Meta);
        var actions = new Part(() => (page.Detail, page.Busy, page.Error, page.CanFinish, page.Guide.State.running, page.Guide.State.guide is null, page.Forge.MergeMethod, maintainers), Actions);
        var ring = new Part(() => page.Loading || page.Busy, () => page.Loading || page.Busy ? ForgeKit.Ring().With(r => { r.HorizontalAlignment = HorizontalAlignment.Right; r.VerticalAlignment = VerticalAlignment.Top; }) : null);
        var banner = new Part(() => page.Banner, () => page.Banner is { } b ? ForgeKit.Banner(b, () => page.Say(null)) : null);
        var stale = new Part(() => page.StaleReview, Stale);
        var tabs = new Part(() => (page.Tab, page.Detail?.pull.changedFiles, page.Detail?.pull.timeline.Count, page.GuidesOn), Tabs);
        parts = [title, meta, actions, ring, banner, stale, tabs];
        var head = new Grid { Padding = new Thickness(24, 24, 24, 12), Children = { Kit.Column(10, title, meta, actions), ring } };
        Content = Kit.Stack(0, ("Auto", Kit.Rule("AuHairline")),
            ("*", Kit.Stack(0, ("Auto", head), ("Auto", banner), ("Auto", stale), ("Auto", tabs), ("Auto", Kit.Rule("AuHairline", 24)), ("*", body)).With(g => g.MaxWidth = Activity.PageWidth + 48)))
            .With(g => g.Background = Tokens.Brush("Canvas"));
        this.Named(page.Title, "fd.pull");
        KeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Escape) return;
            // The first ends the edit and keeps what was written; the next one goes back.
            if (e.OriginalSource is TextBox) Focus(FocusState.Programmatic); else close();
            e.Handled = true;
        };
        void Ask(ForgeAsk ask) => _ = ForgeKit.AskAsync(services, ask);
        IDisposable? back = null;
        this.While(() =>
        {
            // Back goes to the list first, not out of the page.
            back = services.Commands.Handle("navigation.back", close);
            page.Changed += Draw;
            page.Guide.Changed += Draw;
            page.Forge.LinksChanged += Draw;
            page.Asked += Ask;
            if (page.Detail is null) _ = page.LoadAsync();
            _ = page.WatchAsync((watch = new()).Token);
            Draw();
        }, () =>
        {
            page.Changed -= Draw;
            page.Guide.Changed -= Draw;
            page.Forge.LinksChanged -= Draw;
            page.Asked -= Ask;
            back?.Dispose();
            watch?.Cancel();
            page.Guide.Close();
        });
        Draw();
    }

    public PullPage Page { get; }

    private void Draw()
    {
        foreach (var p in parts) p.Refresh();
        UIElement next = (Page.Detail, Page.Error, Page.Tab) switch
        {
            (null, { Length: > 0 }, _) => new NamedGroup(new EmptyState(Texts.Pull_LoadFailed, Page.Error, AppIcon.Warning, action: (Texts.Pull_TryAgain, () => _ = Page.LoadAsync()))).Named(Texts.Pull_LoadFailed, "fd.pull.failed"),
            (null, _, _) => body.Content is FrameworkElement { Tag: "loading" } same ? same : LoadingView(),
            (_, _, "code") => code ??= new PullCodeView(services, Page),
            (_, _, "timeline") => timeline ??= new PullTimeline(services, Page),
            (_, _, "guide") => guide ??= new PullGuideView(services, Page),
            _ => summary,
        };
        if (!ReferenceEquals(body.Content, next)) body.Content = next;
        (next as IPullTab)?.Draw();
    }

    // The head

    private UIElement Title()
    {
        if (!editing)
        {
            var text = Kit.Text(Page.Title, 20, "AuFg", FontWeights.SemiBold, wrap: true).With(t => t.IsTextSelectionEnabled = true).Heading(1).Id("fd.pull.title");
            return Kit.Line(8, ("*", new WrapRow(8).With(w =>
            {
                w.Children.Add(text);
                w.Children.Add(Kit.Text($"#{Page.Number}", 20, "AuMuted"));
                w.Children.Add(ForgeKit.Tiny(AppIcon.Edit, Texts.Pull_EditTitle, () => { editing = true; Draw(); }).Id("fd.pull.editTitle"));
            })), ("28", new Border()));
        }
        var box = Fields.Text(Page.Title, Texts.CreatePull_TitleLabel, double.NaN, height: 32).Id("fd.pull.title.field");
        box.FontSize = 16;
        async Task Save() { if (await Page.SaveTitleAsync(box.Text)) { editing = false; Draw(); } }
        var save = SoftButton.Action(Texts.Pull_Save, () => _ = Save(), true).Id("fd.pull.title.save");
        box.TextChanged += (_, _) => save.IsEnabled = box.Text.Trim().Length > 0 && !Page.Busy;
        box.KeyDown += (_, e) => { if (e.Key == VirtualKey.Enter) { _ = Save(); e.Handled = true; } };
        box.Loaded += (_, _) => { box.Focus(FocusState.Programmatic); box.SelectAll(); };
        return Kit.Line(8, ("*", box), ("Auto", save), ("Auto", SoftButton.Action(Texts.Setting_Cancel, () => { editing = false; Draw(); })));
    }

    private UIElement Meta()
    {
        var (icon, label, ink) = ForgeKit.Of(Page.Status);
        var pill = new Grid { Children = { new Border { Background = ink, Opacity = 0.14, CornerRadius = new CornerRadius(11) }, Kit.Row(4, ForgeKit.Mark(icon, 12, ink), Kit.Text(label, 11.5, weight: FontWeights.SemiBold).Ink(ink)).Pad(8, 3, 8, 3) } };
        Border Tag(string branch) => new() { CornerRadius = new CornerRadius(4), Padding = new Thickness(6, 1, 6, 2), Background = Tokens.Brush("Working", 0.12), MaxWidth = 320, Child = Kit.Text(branch, 11.5, "Working", mono: true), VerticalAlignment = VerticalAlignment.Center };
        var head = new SoftButton { MinHeight = 20, Padding = new Thickness(0), CornerRadius = new CornerRadius(4), Content = Tag(Page.Head) }.Colors(null, "AuFgHover").Does(Page.CopyBranch).Tip(Texts.Pull_CopyBranch).Named(Texts.Pull_CopyBranch, "fd.pull.branch");
        var row = new WrapRow(8);
        void Add(UIElement? e) { if (e is not null) row.Children.Add(e); }
        Add(new NamedGroup(pill).Named(Texts.Pull_StateLabel.Fill(("state", label)), "fd.pull.state"));
        Add(Kit.Text(Page.Author, 12, "AuFg", FontWeights.Medium));
        Add(ForgeKit.Small(Texts.Pull_WantsToMerge));
        Add(head);
        Add(Kit.Icon(AppIcon.GoForward, 11, "TextDim"));
        Add(Tag(Page.Base).Tip(Page.BaseTip));
        if (Page.Detail is { } d)
        {
            var lines = new SoftButton { MinHeight = 20, Padding = new Thickness(4, 0, 4, 0), Content = ForgeKit.Lines(d.pull.additions, d.pull.deletions, 12) }.Colors(null, "AuFgHover").Tip(Texts.Pull_LinesTip).Named(Texts.Pull_LinesTip, "fd.pull.lines");
            Add(lines.Does(() => ForgeKit.Popover(lines, Breakdown(d.breakdown), 336)));
            if (d.checks.Count > 0) Add(ChecksButton(d));
        }
        else Add(ForgeKit.Lines(Page.Row.additions, Page.Row.deletions, 12).Tip(Texts.Pull_LoadingBreakdown).Named(Texts.Pull_LoadingBreakdown));
        if (Page.Stack is { layers.Count: > 1 } stack) Add(StackButton(stack));
        return row;
    }

    private static StackPanel Breakdown(DeskBreakdown b) => Kit.Column(4, [Kit.Text(b.title, 12, "Fg", FontWeights.SemiBold),
        .. b.files.Select(f => Kit.Line(6, ("*", PathText(f.path, 11)), ("Auto", ForgeKit.Lines(f.additions, f.deletions, spacing: 6)))),
        b.more is { } more ? Kit.Text(more, 11, "FgMuted") : null]);

    /// <summary>A path that loses its middle, not its name.</summary>
    internal static TextBlock PathText(string path, double size, string brush = "AuFg")
    {
        var text = Kit.Text(path, size, brush, mono: true).Tip(path);
        if (path.Length > 48) text.Text = path[..20] + "…" + path[^27..];
        return text;
    }

    internal static (AppIcon Icon, Microsoft.UI.Xaml.Media.Brush Ink) CheckMark(DeskCheckLook look) => look switch
    {
        DeskCheckLook.Passed => (AppIcon.CheckCircle, Tokens.Brush("Done")), DeskCheckLook.Quiet => (AppIcon.CheckCircle, Tokens.Brush("AuMuted")),
        DeskCheckLook.Failed => (AppIcon.Error, Tokens.Brush("Removed")), _ => (AppIcon.Clock, Tokens.Fixed(0xE0B04A)),
    };

    internal static Grid CheckRow(AppServices services, DeskCheck c)
    {
        var (icon, ink) = CheckMark(c.look);
        return Kit.Line(6, ("Auto", ForgeKit.Mark(icon, 14, ink)), ("*", Kit.Text(c.name, 12, "AuFg").Tip(c.name)), ("Auto", c.url is { } url ? ForgeKit.Link(Texts.Pull_Details, () => services.OpenLink(url), 11).Named($"{Texts.Pull_Details}, {c.name}") : null));
    }

    private SoftButton ChecksButton(DeskPull d)
    {
        var words = d.checksSummary ?? Texts.Pull_ChecksTitle;
        var (icon, ink) = CheckMark(d.checksFailing ? DeskCheckLook.Failed : DeskCheckLook.Passed);
        var b = new SoftButton { MinHeight = 20, Padding = new Thickness(4, 0, 4, 0), Content = Kit.Row(4, ForgeKit.Mark(icon, 12, ink), ForgeKit.Small(words)) }.Colors(null, "AuFgHover").Tip(Texts.Pull_ChecksTitle)
            .Named(Texts.Pull_ChecksLabel.Fill(("summary", words)), "fd.pull.checks");
        return b.Does(() =>
        {
            var all = false;
            var column = Kit.Column(6);
            void Fill()
            {
                column.Children.Clear();
                column.Fill([Kit.Text(Texts.Pull_ChecksTitle, 12, "Fg", FontWeights.SemiBold), .. (all ? d.checks : d.checks.Take(5)).Select(c => CheckRow(services, c)),
                    d.checks.Count > 5 ? ForgeKit.Link(all ? Texts.Pull_ShowLess : Texts.Pull_ShowAll, () => { all = !all; Fill(); }, 11) : null]);
            }
            Fill();
            ForgeKit.Popover(b, new ScrollViewer { Content = column, MaxHeight = 420 }, 276);
        });
    }

    private StackPanel StackButton(DeskStack s)
    {
        (string, object?)[] values = [("number", s.number), ("position", s.position), ("count", s.layers.Count)];
        var b = new SoftButton { MinHeight = 20, Padding = new Thickness(4, 0, 4, 0), Content = Kit.Row(4, Kit.Icon(AppIcon.Stack, 12, "AuMuted"), ForgeKit.Small(Texts.Stack_Button.Fill(("position", s.position), ("count", s.layers.Count)))) }.Colors(null, "AuFgHover")
            .Tip(Texts.Stack_Tip.Fill(values)).Named(Texts.Stack_Label.Fill(values), "fd.pull.stack");
        b.Does(() => ForgeKit.Popover(b, Kit.Column(4, [Kit.Text(Texts.Stack_Title, 12, "Fg", FontWeights.SemiBold), Kit.Text(Page.StackNote, 11, "AuMuted", wrap: true),
            .. s.layers.Select((l, i) => Kit.Line(6, ("14", ForgeKit.Small($"{i + 1}")), ("Auto", ForgeKit.Mark(AppIcon.PullRequest, 12, Tokens.Brush(l.isDraft ? "AuMuted" : "Done"))), ("Auto", ForgeKit.Small($"#{l.number}")),
                ("*", Kit.Text(l.title, 12, "AuFg", l.number == Page.Number ? FontWeights.SemiBold : null)), ("Auto", Kit.Text(l.baseRef, 10, "TextDim", mono: true))))]), 356));
        var menu = ForgeKit.Tiny(AppIcon.Expand, Texts.Stack_Actions, () => { }).Id("fd.pull.stackActions");
        menu.Does(() => Activity.ShowMenu(menu,
        [
            new("stack.merge", Texts.Stack_MergeThrough.Fill(("number", Page.Number), ("base", Page.StackBase), ("count", Page.StackThrough.Count))) { Run = () => _ = Page.AskStackMergeAsync() },
            new("stack.auto", Texts.Stack_Auto) { Run = () => _ = Page.AskStackAutoAsync() },
            new("stack.rebase", Texts.Stack_Rebase) { Run = () => _ = Page.AskStackRebaseAsync() },
            new("stack.cancel", Texts.Stack_Cancel) { Run = () => _ = Page.AskStackCancelAsync() },
            new("stack.retry", Texts.Stack_Retry) { SeparatorBefore = true, Run = () => _ = Page.LoadStackAsync() },
        ]));
        return Kit.Row(4, b, menu);
    }

    private UIElement Actions()
    {
        var (open, draft, d) = (Page.IsOpen, Page.IsDraft, Page.Detail);
        var row = new WrapRow(6);
        void Add(UIElement e) => row.Children.Add(e);
        SoftButton Opens(SoftButton b, Func<IReadOnlyList<ActivityMenuItem>> items, bool trailing = false) => b.Does(() => Activity.ShowMenu(b, items(), trailing));

        Add(Opens(ForgeKit.Header(Texts.Pull_CheckOut, () => { }, AppIcon.Download, chevron: true).Tip(Texts.Pull_CheckOutTip).Id("fd.pull.checkout"), () =>
        [
            new("checkout.worktree", Texts.Pull_InWorktree) { Tip = Texts.Pull_InWorktreeText, Run = Page.AskWorktree },
            new("checkout.here", Texts.Pull_InRepository) { Tip = Texts.Pull_InRepositoryText, Run = Page.AskCheckout },
            new("checkout.copy", Texts.Pulls_CopyCheckout) { SeparatorBefore = true, Run = Page.CopyCheckout },
        ]));
        Add(ForgeKit.Header(Texts.Pulls_CopyCheckout, Page.CopyCheckout, AppIcon.Copy).Id("fd.pull.copyCheckout"));
        if (d is null && Page.Error.Length == 0) Add(ForgeKit.Ring().Tip(Texts.Pull_ActionsLoading).Named(Texts.Pull_ActionsLoading));
        if (open)
        {
            if (d?.approvalRuns.Count > 0) Add(ForgeKit.Header(Texts.Pull_WorkflowsButton, Page.AskApproveWorkflows, AppIcon.Play).Id("fd.pull.workflows"));
            if (Page.CanFinish) Add(ForgeKit.Header(Texts.Pull_FinishReview, Page.FinishReview, AppIcon.CheckList, true).Id("fd.pull.finish"));
            Add(ForgeKit.Header(Texts.Pull_Approve, Page.AskApprove, AppIcon.Check).Id("fd.pull.approve"));
            if (draft)
            {
                var label = Texts.Pull_ReadyLabel.Fill(("number", Page.Number));
                Add(ForgeKit.Header(Texts.Pull_Ready, () => Page.AskReady(true), AppIcon.Eye).Tip(label).Named(label, "fd.pull.ready"));
            }
            else
            {
                var method = Page.Forge.MergeMethod;
                var merge = ForgeKit.Header(Texts.Pull_MergeNow, () => { }, AppIcon.Merge, true, true).Tip(Texts.Pull_MergeTip.Fill(("method", method))).Id("fd.pull.merge");
                merge.IsEnabled = d is not null;
                Add(Opens(merge, () => [.. new[] { "squash", "merge", "rebase" }.Select(m => new ActivityMenuItem("merge." + m, Rust.MergeMethodLabel(m)) { Checked = m == method, Run = () => Page.AskMerge(m) }),
                    new("merge.auto", Texts.Pull_AutoOn) { SeparatorBefore = true, Run = () => Page.AskAutoMerge(true) }, new("merge.noAuto", Texts.Pull_AutoOff) { Run = () => Page.AskAutoMerge(false) }]));
            }
            if (d?.conflicts == true) Add(ForgeKit.Header(Texts.Pull_Conflicts, () => _ = Page.ResolveConflictsAsync(), AppIcon.Warning).Id("fd.pull.conflicts"));
            if (d?.autoMerge is { } auto)
            {
                var ink = Tokens.Fixed(0x3B82F6);
                Add(new NamedGroup(new Grid { Children = { new Border { Background = ink, Opacity = 0.12, CornerRadius = new CornerRadius(11) }, Kit.Row(4, ForgeKit.Mark(AppIcon.Merge, 12, ink), Kit.Text(auto, 11.5, weight: FontWeights.Medium).Ink(ink)).Pad(8, 3, 8, 3) } })
                    .Tip(Texts.Pull_AutoTip.Fill(("label", auto))).Named(auto, "fd.pull.auto"));
            }
        }
        var more = Opens(ForgeKit.Header(Texts.Pull_More, () => { }, AppIcon.More).Tip(Texts.Pull_MoreTip).Named(Texts.Pull_MoreTip, "fd.pull.more"), More, true);
        var host = Texts.Pull_OpenTip.Fill(("number", Page.Number));
        var web = ForgeKit.Header(Texts.List_OpenOnGitHub, Page.Open, AppIcon.Open).Tip(host).Named(host, "fd.pull.open");
        var line = Kit.Line(6, ("*", row), ("Auto", more), ("Auto", web));
        foreach (var b in new[] { more, web }) b.VerticalAlignment = VerticalAlignment.Top;
        // Nothing twice while a write is under way.
        line.IsHitTestVisible = !Page.Busy;
        line.Opacity = Page.Busy ? 0.6 : 1;
        return line;
    }

    private List<ActivityMenuItem> More()
    {
        var (open, state) = (Page.IsOpen, Page.Status);
        List<ActivityMenuItem> items =
        [
            new("more.ask", Texts.Pull_AskQuestion) { Tip = Texts.Pull_AskQuestionText, Run = Page.AskQuestion },
            new("more.explain", Texts.Pull_Explain) { Run = () => _ = Page.ExplainAsync() },
        ];
        if (Page.Detail is not null && Page.GuidesOn)
        {
            var g = Page.Guide.State;
            items.Add(new("more.guide", g.running ? Texts.Pull_WritingGuide : g.guide is null ? Texts.Pull_WriteGuide : Texts.Pull_RewriteGuide)
            {
                Disabled = g.running, Run = () => { if (g.guide is null) Page.Show("guide"); _ = Page.Guide.WriteAsync(); },
            });
        }
        if (open)
        {
            items.Add(new("more.maintainers", Texts.Pull_Maintainers) { Checked = maintainers, Run = () => { maintainers = !maintainers; _ = Page.AllowEditsAsync(maintainers); } });
            if (Page.IsDraft) items.Add(new("more.ready", Texts.Pull_Ready) { SeparatorBefore = true, Run = () => Page.AskReady(true) });
            else
            {
                items.Add(new("more.draft", Texts.Pull_ToDraft) { SeparatorBefore = true, Run = () => Page.AskReady(false) });
                items.Add(new("more.merge", Texts.Pull_MergeNowAsk) { Run = () => Page.AskMerge() });
            }
            items.Add(new("more.update", Texts.Pull_Update) { SeparatorBefore = true, Run = () => Page.AskUpdate(false) });
            items.Add(new("more.rebase", Texts.Pull_Rebase) { Run = () => Page.AskUpdate(true) });
            items.Add(new("more.auto", Texts.Pull_AutoOn) { Run = () => Page.AskAutoMerge(true) });
            items.Add(new("more.noAuto", Texts.Pull_AutoOff) { Run = () => Page.AskAutoMerge(false) });
        }
        items.Add(new("more.link", Texts.List_CopyLink) { SeparatorBefore = true, Run = Page.CopyLink });
        items.Add(new("more.number", Texts.Pull_CopyNumber) { Run = Page.CopyNumber });
        items.Add(new("more.open", Texts.List_OpenOnGitHub) { Run = Page.Open });
        items.Add(new("more.refresh", Texts.Pull_Refresh) { Run = () => _ = Page.LoadAsync() });
        if (open) items.Add(new("more.close", Texts.Pull_CloseAsk) { SeparatorBefore = true, Destructive = true, Run = () => Page.AskClose() });
        else if (state == PullStatus.Closed) items.Add(new("more.reopen", Texts.Pull_ReopenAsk) { SeparatorBefore = true, Run = Page.AskReopen });
        if (state == PullStatus.Merged) items.Add(new("more.revert", Texts.Pull_Revert) { SeparatorBefore = true, Confirm = Texts.Pull_RevertConfirm, Run = () => _ = Page.RevertAsync() });
        if (!open) items.Add(new("more.branch", Texts.Pull_DeleteBranch) { Run = Page.AskDeleteBranch });
        return items;
    }

    private UIElement? Stale() => Page.StaleReview.Length == 0 ? null : new Border
    {
        Margin = new Thickness(24, 0, 24, 8), CornerRadius = new CornerRadius(8), Padding = new Thickness(12, 8, 12, 8), Background = Tokens.Fixed(ForgeKit.Amber, 0.10),
        Child = Kit.Line(8, ("Auto", ForgeKit.Mark(AppIcon.Warning, 14, Tokens.Fixed(ForgeKit.Amber))), ("*", ForgeKit.Small(Page.StaleReview, "AuFg", true)), ("Auto", ForgeKit.Link(Texts.Pull_ReviewLatest, Page.ReviewLatest))),
    };

    private UIElement Tabs()
    {
        SoftButton Tab(string id, string title, long? count = null)
        {
            var on = Page.Tab == id;
            var words = Kit.Row(5, Kit.Text(title, 14, on ? "AuFg" : "AuMuted", FontWeights.Medium), count is { } n ? ForgeKit.Small($"{n}") : null);
            var b = new SoftButton { CornerRadius = new CornerRadius(4), Padding = new Thickness(0), Content = Kit.Column(6, words, new Border { Height = 2, Background = on ? Tokens.Brush("AuFg") : Tokens.Clear }) }.Colors(null, "AuFgHover");
            AutomationProperties.SetItemStatus(b, on ? "selected" : "");
            return b.Does(() => Page.Show(id)).Named(title, "fd.pull.tab." + id);
        }
        return Kit.Row(18, Tab("summary", Texts.Pull_TabSummary), Tab("code", Texts.Pull_TabCode, Page.Detail?.pull.changedFiles), Tab("timeline", Texts.Pull_TabTimeline, Page.Detail?.pull.timeline.Count),
            Page.GuidesOn ? Tab("guide", Texts.Pull_TabGuide) : null).Pad(24, 0, 24, 0);
    }

    private static ScrollViewer LoadingView()
    {
        Border Bar(double width) => new() { Width = width, Height = 10, CornerRadius = new CornerRadius(4), Background = Tokens.Brush("Hairline"), HorizontalAlignment = HorizontalAlignment.Left };
        var left = Kit.Column(14, Kit.Row(8, ForgeKit.Ring(), ForgeKit.Small(Texts.Pull_LoadingConversation)), Bar(320), Bar(240), Bar(280));
        var right = Kit.Column(8, Kit.Text(Texts.Pull_Reviewers, 12, "AuMuted", FontWeights.SemiBold), Bar(60).Named(Texts.Pull_ReviewersLoading));
        return new ScrollViewer { Tag = "loading", Content = Kit.Line(28, ("*", left), ("260", right)).With(g => { g.MaxWidth = 1100; g.Padding = new Thickness(24); }) };
    }
}

/// <summary>A tab of the page: it draws itself again when the page changed.</summary>
internal interface IPullTab
{
    void Draw();
}

/// <summary>The tab Timeline: what happened, in the order the button says.</summary>
internal sealed partial class PullTimeline : UserControl, IPullTab
{
    private readonly PullPage page;
    private readonly AppServices services;
    private readonly Part part;
    private ulong? editing;

    public PullTimeline(AppServices services, PullPage page)
    {
        (this.services, this.page) = (services, page);
        IsTabStop = false;
        part = new Part(() => (page.Detail, page.MetaJson, page.TimelineNewest, editing), Build);
        Content = new ScrollViewer { Content = part, IsTabStop = false }.Id("fd.pull.timeline");
    }

    public void Draw() => part.Refresh();

    private UIElement Build()
    {
        var newest = page.TimelineNewest;
        var order = newest ? Texts.Pull_ShowOldest : Texts.Pull_ShowNewest;
        var toggle = new SoftButton
        {
            MinHeight = 24, Padding = new Thickness(6, 0, 6, 0), HorizontalAlignment = HorizontalAlignment.Right,
            Content = Kit.Row(5, Kit.Icon(AppIcon.Sort, 12, "AuMuted"), Kit.Text(newest ? Texts.Pull_NewestFirst : Texts.Pull_OldestFirst, 11.5, "AuMuted", FontWeights.Medium)),
        }.Colors(null, "AuFgHover").Does(() => page.TimelineNewest = !newest).Tip(order).Named(order, "fd.pull.timeline.order").Pad(0, 0, 0, 12);
        return Kit.Column(0, [toggle, .. page.Timeline.Select(Entry)]).With(c => { c.MaxWidth = 900; c.Padding = new Thickness(24); });
    }

    private FrameworkElement Entry(DeskTimelineRow e)
    {
        var (icon, ink) = e.look switch
        {
            DeskTimelineLook.Commit => (AppIcon.Commit, Tokens.Brush("AuMuted")), DeskTimelineLook.Comment => (AppIcon.Comment, Tokens.Brush("AuMuted")),
            DeskTimelineLook.Approved => (AppIcon.Eye, Tokens.Brush("Done")), DeskTimelineLook.ChangesRequested => (AppIcon.Eye, Tokens.Brush("Removed")), DeskTimelineLook.Review => (AppIcon.Eye, Tokens.Brush("AuMuted")),
            DeskTimelineLook.Merged => (AppIcon.Merge, Tokens.Fixed(ForgeKit.Merged)), DeskTimelineLook.Closed => (AppIcon.Error, Tokens.Brush("Removed")), _ => (AppIcon.PullRequest, Tokens.Brush("AuMuted")),
        };
        var mark = new Border { Width = 22, Height = 22, CornerRadius = new CornerRadius(11), Background = Tokens.Brush("Pill"), Child = ForgeKit.Mark(icon, 12, ink), VerticalAlignment = VerticalAlignment.Top };
        var words = Kit.Row(6, e.author.Length > 0 ? Kit.Text(e.author, 12.5, "AuFg", FontWeights.SemiBold) : null, ForgeKit.Small(e.verb), e.sha is { } sha ? Kit.Text(Rust.ShortSha(sha), 11, "Working", mono: true) : null,
            Kit.Text(ForgeKit.Age(e.at), 12, "TextDim").Tip(ForgeKit.Moment(services, e.at)));
        UIElement? actions = e.look switch
        {
            DeskTimelineLook.Commit when e.sha is { } full => ForgeKit.Tiny(AppIcon.Code, Texts.Pull_ViewCommit.Fill(("sha", full)), () => page.Code.ShowCommit(e)),
            DeskTimelineLook.Comment => CommentParts.Actions(() => page.Quote(e.author, e.text), null, e.can_edit() ? () => { editing = e.commentId; Draw(); } : null, e.url is { } url ? () => page.OpenLink(url) : null, null),
            _ => null,
        };
        UIElement? text = e.look == DeskTimelineLook.Comment && editing is { } id && id == e.commentId
            ? CommentParts.Editor(e.text, async t => { if (await page.SaveCommentAsync(id, t)) editing = null; Draw(); }, () => { editing = null; Draw(); })
            : e.text.Length == 0 ? null
            : e.look == DeskTimelineLook.Commit ? Kit.Text(e.text, 12, "AuFg", wrap: true).With(t => { t.MaxLines = 2; t.TextTrimming = TextTrimming.CharacterEllipsis; })
            : ForgeKit.Text(services, e.text);
        return Kit.Line(10, ("Auto", mark), ("*", Kit.Column(4, Kit.Line(8, ("*", words), ("Auto", actions)), text))).Pad(0, 8, 0, 8);
    }
}

internal static class TimelineRows
{
    /// <summary>A comment of the account of the machine, with an id.</summary>
    public static bool can_edit(this DeskTimelineRow row) => row.canEdit && row.commentId is not null;
}
