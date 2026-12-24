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

/// <summary>The tab Code: the options, the files, the diff with its conversations under the lines.</summary>
internal sealed partial class PullCodeView : UserControl, IPullTab
{
    private readonly AppServices services;
    private readonly PullPage page;
    private readonly PullCode code;
    private readonly Part toolbar, files, notes;
    private readonly DiffList list;
    private readonly ContentControl pane = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch, IsTabStop = false };
    private readonly ColumnDefinition filesColumn = new();
    private object? drawn;
    private string? pending;

    public PullCodeView(AppServices services, PullPage page)
    {
        (this.services, this.page, code) = (services, page, page.Code);
        IsTabStop = false;
        list = new DiffList(new DiffLook
        {
            Font = Families.Mono, NumberWidth = 38, Tint = 0.13, Card = true, Wrap = code.Wrap,
            Press = (path, line) => { if (page.IsOpen) page.StartDraft(path, line); },
            Menu = LineMenu,
            Quote = h => code.Quote($"{h.Path} {h.Range}", h.Text),
        }, Texts.Pull_TabCode, "fd.pull.diff") { Inset = new Thickness(16) };
        toolbar = new Part(() => (page.Detail, code.Commit, code.ViewedCount, code.AllFiles.Count, code.HiddenTests, code.Split, code.Wrap, code.HideWhitespace, code.HideTests, code.FileTree), Toolbar);
        files = new Part(() => (page.Detail, code.Diff, code.Diff?.Files().Count, code.HideTests, code.ShownFiles, code.ViewedCount, code.LoadingMore, code.MoreError, code.Selected, page.Number), Files);
        notes = new Part(() => (code.HasMorePages, code.Withheld), Notes);
        var line = new Grid { ColumnDefinitions = { filesColumn, new ColumnDefinition() }, Children = { files, pane } };
        Grid.SetColumn(pane, 1);
        Content = Kit.Stack(0, ("Auto", toolbar), ("Auto", Kit.Rule("AuHairline")), ("Auto", notes), ("*", line));
        code.FileAsked += path => { pending = path; if (code.Loaded) GoTo(); };
    }

    public void Draw()
    {
        foreach (var p in new[] { toolbar, files, notes }) p.Refresh();
        filesColumn.Width = new GridLength(code.FileTree ? 260 : 0);
        if (code.Error.Length > 0 && !code.Loading) { pane.Content = Failed(); return; }
        if (!code.Loaded)
        {
            pane.Content = new NamedGroup(Kit.Column(8, ForgeKit.Ring().With(r => r.HorizontalAlignment = HorizontalAlignment.Center), ForgeKit.Small(Texts.Code_Loading)).With(c => { c.HorizontalAlignment = HorizontalAlignment.Center; c.VerticalAlignment = VerticalAlignment.Center; })).Named(Texts.Code_Loading);
            return;
        }
        if (!ReferenceEquals(pane.Content, list)) pane.Content = list;
        _ = ShowAsync();
    }

    private FrameworkElement Failed()
    {
        var f = Rust.PullDiffFailure(code.Error, "GitHub");
        return new NamedGroup(new EmptyState(f.title, f.text, AppIcon.Warning, action: (Texts.Code_LoadDiff, () => _ = code.LoadAsync(true)))).Named(f.title, "fd.pull.diff.failed");
    }

    // The bar

    private UIElement Toolbar()
    {
        SoftButton? scope = null;
        var commits = code.Commits;
        if (commits.Count > 0)
        {
            scope = new SoftButton { MinHeight = 24, CornerRadius = new CornerRadius(6), Padding = new Thickness(8, 0, 8, 0), Content = Kit.Row(4, Kit.Text(code.ScopeTitle, 12, "AuFg", FontWeights.Medium).With(t => t.MaxWidth = 260), Kit.Icon(AppIcon.Expand, 10, "AuMuted")) }
                .Colors("Pill", "AuFgHover").Named(Texts.Code_Scope.Fill(("title", code.ScopeTitle)), "fd.pull.scope");
            scope.Does(() => Activity.ShowMenu(scope, [new("scope.all", Texts.Code_AllCommits) { Checked = code.Commit is null, Run = () => code.Choose(null) },
                .. commits.Select((c, i) => new ActivityMenuItem("scope." + i, PullCode.FirstLine(c.text)) { Value = Rust.ShortSha(c.sha!), SeparatorBefore = i == 0, Checked = c.sha == code.Commit?.sha, Run = () => code.Choose(c) })]));
        }
        var viewed = ForgeKit.Small(Texts.Code_Viewed.Fill(("viewed", code.ViewedCount), ("total", code.AllFiles.Count)), "TextDim").Tip(Texts.Code_ViewedTip).Id("fd.pull.viewed");
        var hidden = code.HiddenTests == 0 ? null : ForgeKit.Small(code.HiddenTests == 1 ? Texts.Code_OneHidden : Texts.Code_Hidden.Fill(("count", code.HiddenTests)), "TextDim");
        var layout = Kit.Row(2, SoftButton.OfIcon(AppIcon.StackedView, Texts.Code_Stacked, () => code.Split = false, 28, 14, "AuMuted", !code.Split).State(code.Split ? "" : "selected").Id("fd.pull.stacked"),
            SoftButton.OfIcon(AppIcon.SplitView, Texts.Code_Split, () => code.Split = true, 28, 14, "AuMuted", code.Split).State(code.Split ? "selected" : "").Id("fd.pull.split"));
        var options = SoftButton.OfIcon(AppIcon.Options, Texts.Code_Options, () => { }, 28, 14, "AuMuted").Id("fd.pull.options");
        options.Does(() => Activity.ShowMenu(options,
        [
            new("o.spaces", code.HideWhitespace ? Texts.Code_ShowSpaces : Texts.Code_HideSpaces) { Run = () => code.HideWhitespace = !code.HideWhitespace },
            new("o.wrap", code.Wrap ? Texts.Code_WrapOff : Texts.Code_WrapOn) { Run = () => code.Wrap = !code.Wrap },
            new("o.tests", code.HideTests ? Texts.Code_ShowTests : Texts.Code_HideTests) { Run = () => code.HideTests = !code.HideTests },
            new("o.tree", code.FileTree ? Texts.Code_HideTree : Texts.Code_ShowTree) { Run = () => code.FileTree = !code.FileTree },
            new("o.expand", Texts.Code_ExpandAll) { SeparatorBefore = true, Run = () => code.CollapseAll(false) },
            new("o.collapse", Texts.Code_CollapseAll) { Run = () => code.CollapseAll(true) },
        ], true));
        return Kit.Line(8, ("Auto", scope), ("Auto", viewed), ("Auto", hidden), ("*", new Border()), ("Auto", new NamedGroup(layout).Named(Texts.Code_Layout)), ("Auto", options)).With(g => g.Padding = new Thickness(16, 8, 16, 8));
    }

    private UIElement? Notes()
    {
        StackPanel Note(string text) => Kit.Row(6, ForgeKit.Mark(AppIcon.Warning, 13, Tokens.Fixed(ForgeKit.Amber)), ForgeKit.Small(text));
        return !code.HasMorePages && !code.Withheld ? null : Kit.Column(4, code.HasMorePages ? Note(Texts.Code_Partial) : null, code.Withheld ? Note(Texts.Code_Withheld).Named(Texts.Code_WithheldLabel) : null).With(c => c.Padding = new Thickness(16, 8, 16, 0));
    }

    // The files

    private UIElement Files()
    {
        var all = code.Files;
        var viewed = code.Viewed(all);
        var rows = Kit.Column(0);
        foreach (var f in all.Take(code.ShownFiles))
        {
            var v = viewed[f.path];
            var tick = ForgeKit.Check("", v.viewed && !v.changed, on => code.Tick(f, on), v.changed ? Texts.Code_Changed : Texts.Code_IsViewed).Tip(v.changed ? Texts.Code_ChangedTip : Texts.Code_IsViewed);
            tick.Named($"{(v.changed ? Texts.Code_Changed : Texts.Code_IsViewed)}, {f.path}");
            var name = new SoftButton { MinHeight = 24, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch, Padding = new Thickness(4, 0, 4, 0), CornerRadius = new CornerRadius(5),
                Content = Kit.Line(5, ("Auto", Kit.Icon(AppIcon.File, 12, "TextDim")), ("*", ForgeKit.Small(f.path[(f.path.LastIndexOf('/') + 1)..], "AuFg")), ("Auto", v.changed ? Kit.Text(Texts.Code_Changed, 10, "TextDim") : null), ("Auto", ForgeKit.Lines(f.additions, f.deletions))) }
                .Colors(code.Selected == f.path ? "FgActiveTab" : null, "AuFgHover").Does(() => code.ShowFile(f.path)).Tip(f.path).Named(f.path);
            rows.Children.Add(Kit.Line(4, ("Auto", tick), ("*", name)).With(g => g.Padding = new Thickness(12, 2, 8, 2)));
        }
        if (all.Count > code.ShownFiles) rows.Children.Add(ForgeKit.Link(Texts.Code_MoreFiles, code.ShowMoreFiles).Pad(12, 6, 0, 0));
        else if (code.HasMorePages)
        {
            if (code.MoreError.Length > 0) rows.Children.Add(Kit.Row(6, Kit.Text(Texts.Code_MoreFailed, 11, "Removed"), ForgeKit.Link(Texts.Connection_Retry, () => _ = code.MoreAsync()).Named(Texts.Code_RetryFiles)).Pad(12, 6, 0, 0));
            else rows.Children.Add(ForgeKit.Link(code.LoadingMore ? Texts.Code_LoadingFiles : Texts.Code_MoreFiles, () => _ = code.MoreAsync(), enabled: !code.LoadingMore).Named(Texts.Code_MoreFiles, "fd.pull.moreFiles").Pad(12, 6, 0, 0));
        }
        return new NamedGroup(new ScrollViewer { Content = rows.Pad(0, 8, 0, 16), IsTabStop = false }).Named(Texts.Code_Files.Fill(("number", page.Number)), "fd.pull.files");
    }

    // The diff

    private IReadOnlyList<ActivityMenuItem> LineMenu(string path, DiffCell line)
    {
        var at = Rust.ReviewLine(path, line);
        List<ActivityMenuItem> items = [];
        if (page.IsOpen) items.Add(new("line.review", Texts.Code_AddToReview) { Icon = AppIcon.Comment, Run = () => page.StartDraft(path, line) });
        items.Add(new("line.agent", Texts.Code_AddToAgent) { Icon = AppIcon.AddChat, Run = () => code.Quote(at.place, line.text) });
        items.Add(new("line.fix", Texts.Pull_FixInThread) { Icon = AppIcon.Wrench, Run = () => _ = page.FixAsync(at.place, line.text) });
        items.Add(new("line.copy", Texts.Code_CopyLine) { Icon = AppIcon.Copy, Run = () => services.Copy(line.text, "") });
        return items;
    }

    private async Task ShowAsync()
    {
        var diff = code.Diff!;
        var shown = code.Shown;
        var (split, spaces, open) = (code.Split, code.HideWhitespace, shown.Select(f => !code.IsCollapsed(f.path)).ToList());
        var placed = code.Placed;
        var (pendings, draft) = (page.Pending.ToList(), page.DraftLine);
        object state = (diff, shown.Count, split, spaces, code.Wrap, string.Join(',', open), page.Threads, pendings.Count, draft, page.MetaJson, code.Commit);
        if (Equals(state, drawn)) return;
        drawn = state;
        list.Look.Wrap = code.Wrap;
        var stats = page.Detail?.pull.files.DistinctBy(f => f.path).ToDictionary(f => f.path) ?? [];
        var longest = 0;
        await list.ShowAsync(() =>
        {
            var items = new List<DiffItem>();
            for (var i = 0; i < shown.Count; i++)
            {
                var (f, isOpen) = (shown[i], open[i]);
                items.Add(new ViewItem("file:" + f.path, (f, isOpen, split), () => Head(f, isOpen, split)));
                if (isOpen)
                {
                    var mine = placed.Where(t => t.thread.path == f.path).ToList();
                    foreach (var (h, n) in diff.Hunks(f.path, split, spaces).Select((h, n) => (h, n)))
                    {
                        items.Add(new HunkItem(f.path, h.header, h.range ?? "", h.text, $"hunk:{f.path}#{n}"));
                        foreach (var row in h.rows)
                        {
                            var key = (row.left ?? row.right)!.key;
                            items.Add(new LineItem(f.path, row, split, key));
                            longest = Math.Max(longest, Math.Max(row.left?.text.Length ?? 0, row.right?.text.Length ?? 0) * (split ? 2 : 1));
                            foreach (var cell in Sides(row)) Under(items, f.path, cell, mine, pendings, draft);
                        }
                    }
                    if (!f.hasLines)
                    {
                        var size = stats.TryGetValue(f.path, out var s) ? s.additions + s.deletions : f.added + f.removed;
                        items.Add(new ViewItem("none:" + f.path, size > 0, () => Side(ForgeKit.Small(size > 0 ? Texts.Code_TooLarge : Texts.Code_NoText, "TextDim", true).Pad(10, 10, 10, 10))));
                    }
                    foreach (var t in mine.Where(t => t.place == ThreadPlace.FileFoot)) items.Add(Thread(t.thread, true));
                }
                items.Add(new ViewItem("end:" + f.path, null, () => new Border { Height = 8, Margin = new Thickness(0, 0, 0, 14), CornerRadius = new CornerRadius(0, 0, 8, 8), BorderBrush = Tokens.Brush("CardBorder"), BorderThickness = new Thickness(1, 0, 1, 1) }));
            }
            if (shown.Count == 0) items.Add(new ViewItem("empty", code.Commit?.sha, () => ForgeKit.Small(code.Commit is null ? Texts.Code_None : Texts.Code_NoneInCommit)));
            var off = placed.Where(t => t.place == ThreadPlace.OffDiff).ToList();
            if (off.Count > 0 && code.Commit is null)
            {
                items.Add(new ViewItem("off", null, () => Kit.Text(Texts.Code_OffDiff, 12, "AuFg", FontWeights.SemiBold).Heading(3).Pad(0, 0, 0, 4)));
                foreach (var t in off) items.Add(Thread(t.thread, true, false));
            }
            return items;
        });
        list.Longest = code.Wrap ? 0 : longest;
        list.Repaint();
        GoTo();
    }

    private static IEnumerable<DiffCell> Sides(DiffRow row)
    {
        if (row.left is { } l) yield return l;
        // A line that did not change is the same on both sides.
        if (row.right is { } r && !(row.left is { kind: DiffLineType.Context } && r.kind == DiffLineType.Context)) yield return r;
    }

    private void Under(List<DiffItem> items, string path, DiffCell cell, List<PlacedThread> threads, List<PendingComment> pendings, ReviewLine? draft)
    {
        foreach (var t in threads.Where(t => t.place == ThreadPlace.Line && Rust.ThreadIsOnLine(t.thread, cell))) items.Add(Thread(t.thread, false));
        if (pendings.Count == 0 && draft is null) return;
        var here = Rust.ReviewLine(path, cell);
        foreach (var p in pendings.Where(p => p.Line == here)) items.Add(new ViewItem($"pending:{here.place}{here.side}{pendings.IndexOf(p)}", p, () => Side(Pending(p))));
        if (draft == here) items.Add(new ViewItem($"draft:{here.place}{here.side}", null, () => Side(Draft(here))));
    }

    private ViewItem Thread(PullThread t, bool showPath, bool card = true)
    {
        FrameworkElement Make() => new ThreadCard(services, page, t, showPath);
        return new ViewItem("thread:" + t.id, (t, page.Viewer, showPath), () => card ? Side(Make().Pad(10, 6, 10, 6)) : Make().Pad(0, 0, 0, 8));
    }

    /// <summary>Something between the lines, with the sides of the card.</summary>
    private static Border Side(FrameworkElement content) => new() { Child = content, BorderBrush = Tokens.Brush("CardBorder"), BorderThickness = new Thickness(1, 0, 1, 0) };

    private Border Head(PullDiffFile f, bool open, bool split)
    {
        var label = (open ? Texts.Code_Collapse : Texts.Code_Expand).Fill(("path", f.path));
        var face = Kit.Line(6, ("Auto", Kit.Icon(open ? AppIcon.Expand : AppIcon.Next, 11, "AuMuted")), ("Auto", Kit.Text(f.path, 12, "AuFg", FontWeights.Medium, mono: true)), ("*", Kit.Text(f.status, 10.5, "TextDim")), ("Auto", ForgeKit.Lines(f.added, f.removed)));
        var b = new SoftButton { HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch, CornerRadius = new CornerRadius(7, 7, 0, 0), Padding = new Thickness(10, 7, 10, 7), Content = face }
            .Colors(null, "AuFgHover").Does(() => { code.Collapse(f.path, open); page.Tell(); }).Named(label, "fd.pull.file." + f.path);
        AutomationProperties.SetHelpText(b, (split ? Texts.Code_SplitCard : Texts.Code_StackedCard).Fill(("path", f.path)));
        return new Border { CornerRadius = new CornerRadius(8, 8, 0, 0), Background = Tokens.Brush("Pill", 0.6), BorderBrush = Tokens.Brush("CardBorder"), BorderThickness = new Thickness(1, 1, 1, 0), Child = b };
    }

    private Border Pending(PendingComment p) => new()
    {
        Margin = new Thickness(10, 6, 10, 6), CornerRadius = new CornerRadius(8), Padding = new Thickness(8), Background = Tokens.Brush("Working", 0.06), BorderBrush = Tokens.Brush("Working", 0.35), BorderThickness = new Thickness(1),
        Child = Kit.Line(8, ("Auto", Kit.Icon(AppIcon.Clock, 13, "Working").With(i => i.VerticalAlignment = VerticalAlignment.Top)), ("*", Kit.Column(4, Kit.Text(p.Line.place, 11, "AuMuted", mono: true), Kit.Text(p.Body, 12.5, "AuFg", wrap: true).With(t => { t.MaxLines = 4; t.TextTrimming = TextTrimming.CharacterEllipsis; }), ForgeKit.Small(Texts.Review_Pending))),
            ("Auto", ForgeKit.Tiny(AppIcon.Delete, Texts.Review_Discard, () => page.Discard(p)).With(b => b.VerticalAlignment = VerticalAlignment.Top))),
    };

    private Border Draft(ReviewLine line)
    {
        var box = ForgeKit.Editor("", Texts.Review_Placeholder, Texts.Review_LineComment, 60, 140, 12.5).Id("fd.pull.draft");
        var add = SoftButton.Action(Texts.Code_AddToReview, () => page.AddDraft(box.Lines()), true, height: 24).Tip("Ctrl+Enter").Id("fd.pull.draft.add");
        add.IsEnabled = false;
        box.TextChanged += (_, _) => add.IsEnabled = box.Text.Trim().Length > 0;
        box.OnCtrlEnter(() => page.AddDraft(box.Lines()));
        box.KeyDown += (_, e) => { if (e.Key == VirtualKey.Escape) { page.CancelDraft(); e.Handled = true; } };
        box.Loaded += (_, _) => box.Focus(FocusState.Programmatic);
        return new Border
        {
            Margin = new Thickness(10, 6, 10, 6), CornerRadius = new CornerRadius(8), Padding = new Thickness(8), Background = Tokens.Brush("Hairline", 0.25),
            Child = Kit.Column(6, Kit.Text(line.place, 11, "AuMuted", mono: true), box, Kit.Row(6, SoftButton.Action(Texts.Setting_Cancel, page.CancelDraft, height: 24), add).With(r => r.HorizontalAlignment = HorizontalAlignment.Right)),
        };
    }

    private void GoTo()
    {
        if (pending is not { } path) return;
        pending = null;
        services.Post(() => list.GoTo("file:" + path));
    }
}

/// <summary>A conversation of the review on a line (PrReviewThreadCard): folded once it is resolved.</summary>
internal sealed partial class ThreadCard : UserControl
{
    private readonly AppServices services;
    private readonly PullPage page;
    private readonly PullThread thread;
    private readonly bool showPath;
    private bool expanded, replying, busy;
    private string? editing;
    private string error = "", reply = "";

    public ThreadCard(AppServices services, PullPage page, PullThread thread, bool showPath)
    {
        (this.services, this.page, this.thread, this.showPath) = (services, page, thread, showPath);
        IsTabStop = false;
        Draw();
    }

    private void Draw()
    {
        var name = thread.line is { } n ? Texts.Review_ConversationLine.Fill(("path", thread.path), ("line", n)) : Texts.Review_Conversation.Fill(("path", thread.path));
        Content = new NamedGroup(new Border { CornerRadius = new CornerRadius(8), Padding = new Thickness(10), Background = Tokens.Brush("Pill", 0.5), BorderBrush = Tokens.Brush("CardBorder"), BorderThickness = new Thickness(1), Child = thread.resolved && !expanded ? Folded() : Whole() })
            .Named(name, "fd.review." + thread.id);
    }

    private SoftButton Folded() => SoftButton.OfRow(Kit.Row(6, Kit.Icon(AppIcon.CheckCircle, 13, "Done"), ForgeKit.Small(Texts.Review_ResolvedOne, "AuFg"), ForgeKit.Small(thread.comments.FirstOrDefault()?.author ?? "", "TextDim")),
        () => { expanded = true; Draw(); }, 22, 5).Named(Texts.Review_ResolvedOne);

    private StackPanel Whole()
    {
        var head = showPath || thread.outdated ? Kit.Row(8, showPath ? Kit.Text(thread.place, 11, "AuMuted", mono: true) : null, thread.outdated ? ForgeKit.Small(Texts.Review_Outdated, "TextDim") : null) : null;
        return Kit.Column(8, [head, .. thread.comments.Select(Comment), thread.hasMore ? ForgeKit.Link(Texts.Review_LoadMore, () => _ = page.LoadMoreCommentsAsync(), 11) : null,
            error.Length > 0 ? ForgeKit.Small(error, "Stop", true) : null, replying ? Reply() : Buttons()]);
    }

    private StackPanel Comment(PullThreadComment c)
    {
        var mine = c.databaseId is not null && c.author == page.Viewer && page.Viewer.Length > 0;
        var head = Kit.Line(6, ("Auto", Kit.Text(c.author, 12, "AuFg", FontWeights.SemiBold)), ("*", Kit.Text(ForgeKit.Age(c.createdAt), 11, "TextDim").Tip(ForgeKit.Moment(services, c.createdAt))),
            ("Auto", ForgeKit.Tiny(AppIcon.AddChat, Texts.Pull_AddToChat, () => page.Quote(c.author, $"{thread.place}\n{c.body}"))), ("Auto", mine ? ForgeKit.Tiny(AppIcon.Edit, Texts.Review_Edit, () => { editing = c.id; Draw(); }) : null));
        return Kit.Column(4, head, editing == c.id
            ? CommentParts.Editor(c.body, async text => { error = await page.EditThreadCommentAsync(c.databaseId!.Value, text) ?? ""; if (error.Length == 0) editing = null; Draw(); }, () => { editing = null; Draw(); })
            : ForgeKit.Text(services, c.body, 12.5));
    }

    private StackPanel Buttons() => Kit.Row(6,
        ForgeKit.Chrome(Texts.Review_Reply, () => { replying = true; Draw(); }).Id("fd.review.reply"),
        ForgeKit.Chrome(thread.resolved ? Texts.Review_Unresolve : Texts.Review_Resolve, () => _ = page.ToggleResolvedAsync(thread)).Id("fd.review.resolve"),
        thread.resolved ? ForgeKit.Chrome(Texts.Review_Collapse, () => { expanded = false; Draw(); }) : null);

    private StackPanel Reply()
    {
        var box = ForgeKit.Editor(reply, Texts.Review_Reply, Texts.Review_ReplyLabel, 32, 130, 12.5).Id("fd.review.reply.field");
        var post = SoftButton.Action(busy ? Texts.Review_Posting : Texts.Review_Reply, () => _ = Send(), true, height: 24).Named(Texts.Review_PostReply, "fd.review.reply.post");
        post.IsEnabled = !busy && reply.Trim().Length > 0;
        box.TextChanged += (_, _) => { reply = box.Lines(); post.IsEnabled = !busy && reply.Trim().Length > 0; };
        box.OnCtrlEnter(() => _ = Send());
        box.Loaded += (_, _) => { if (!busy) box.Focus(FocusState.Programmatic); };
        return Kit.Column(6, box, Kit.Row(6, SoftButton.Action(Texts.Setting_Cancel, () => { replying = false; Draw(); }, height: 24), post).With(r => r.HorizontalAlignment = HorizontalAlignment.Right));
    }

    private async Task Send()
    {
        if (busy || reply.Trim().Length == 0) return;
        busy = true;
        Draw();
        error = await page.ReplyAsync(thread, reply.Trim()) ?? "";
        busy = false;
        if (error.Length == 0) (replying, reply) = (false, "");
        Draw();
    }
}
