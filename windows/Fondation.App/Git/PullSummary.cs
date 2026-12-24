using Fondation.App.Controls;
using Fondation.App.Git;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.GitViews;

/// <summary>What stands on a comment, wherever it is: its actions, its editor.</summary>
internal static class CommentParts
{
    /// <summary>Add a reaction, Add to chat, Edit comment, Open on GitHub, Fix in a thread. Null: not offered.</summary>
    public static StackPanel Actions(Action quote, Action<string>? react, Action? edit, Action? open, Action? fix)
    {
        SoftButton? face = null;
        if (react is not null)
        {
            face = ForgeKit.Tiny(AppIcon.React, Texts.Pull_AddReaction, () => { });
            face.Does(() =>
            {
                Flyout? menu = null;
                var row = Kit.Row(2, [.. Rust.PullReactions().Select(r => new SoftButton { Width = 28, Height = 28, Content = new TextBlock { Text = r.emoji, FontSize = 15 } }.Colors(null, "AuFgHover").Does(() => { menu?.Hide(); react(r.name); }).Tip(r.name).Named(r.name))]);
                menu = ForgeKit.Popover(face, row, 240);
            });
        }
        return Kit.Row(2, face, ForgeKit.Tiny(AppIcon.AddChat, Texts.Pull_AddToChat, quote), edit is null ? null : ForgeKit.Tiny(AppIcon.Edit, Texts.Pull_EditComment, edit),
            open is null ? null : ForgeKit.Tiny(AppIcon.Open, Texts.List_OpenOnGitHub, open).Named(Texts.Pull_OpenComment), fix is null ? null : ForgeKit.Tiny(AppIcon.Wrench, Texts.Pull_FixInThread, fix));
    }

    public static StackPanel Editor(string text, Func<string, Task> save, Action cancel)
    {
        var box = ForgeKit.Editor(text, "", Texts.Pull_EditComment, 60, 160, 12.5);
        SoftButton? button = null;
        var busy = false;
        async Task Go()
        {
            if (busy || box.Text.Trim().Length == 0) return;
            busy = true;
            button!.IsEnabled = false;
            ((button.Content as StackPanel)?.Children[0] as TextBlock)?.SetValue(TextBlock.TextProperty, Texts.Pull_Saving);
            await save(box.Lines());
        }
        button = SoftButton.Action(Texts.Pull_Save, () => _ = Go(), true, height: 24);
        box.TextChanged += (_, _) => button.IsEnabled = !busy && box.Text.Trim().Length > 0;
        box.OnCtrlEnter(() => _ = Go());
        box.Loaded += (_, _) => box.Focus(FocusState.Programmatic);
        return Kit.Column(6, box, Kit.Row(6, SoftButton.Action(Texts.Setting_Cancel, cancel, height: 24), button).With(r => r.HorizontalAlignment = HorizontalAlignment.Right));
    }

    /// <summary>ForgeCommentCard: who, when, what can be done, the text.</summary>
    public static Border Card(AppServices services, string author, string at, string body, string? url, UIElement? actions, UIElement? content = null)
    {
        var more = ForgeKit.Tiny(AppIcon.More, Texts.Pull_More, () => { });
        more.Does(() => Activity.ShowMenu(more, [new("comment.copy", Texts.Pull_CopyText) { Icon = AppIcon.Copy, Run = () => services.Copy(body, "") },
            .. url is { Length: > 0 } link ? new ActivityMenuItem[] { new("comment.link", Texts.List_CopyLink) { Icon = AppIcon.Link, Run = () => services.Copy(link, "") }, new("comment.open", Texts.List_OpenOnGitHub) { Icon = AppIcon.Open, Run = () => services.OpenLink(link) } } : []], true));
        var head = Kit.Line(6, ("Auto", Kit.Icon(AppIcon.Account, 14, "AuMuted")), ("Auto", Kit.Text(author, 12.5, "AuFg", FontWeights.SemiBold)), ("*", Kit.Text(ForgeKit.Age(at), 12, "TextDim").Tip(ForgeKit.Moment(services, at))), ("Auto", actions), ("Auto", more));
        return Kit.Box(Kit.Column(8, head, content ?? (body.Trim().Length == 0 ? Kit.Text(Texts.Pull_NoText, 12, "TextDim").With(t => t.FontStyle = Windows.UI.Text.FontStyle.Italic) : ForgeKit.Text(services, body))), "CardBg", "CardBorder", 8, new Thickness(12));
    }
}

/// <summary>The tab Summary: description, comments and composer on the left; reviewers, labels, checks, mergeability, threads on the right.</summary>
internal sealed partial class PullSummary : UserControl, IPullTab
{
    private readonly AppServices services;
    private readonly PullPage page;
    private readonly List<Part> parts;
    private readonly PullComposer composer;
    private bool editingBody;
    private ulong? editingComment;

    public PullSummary(AppServices services, PullPage page)
    {
        (this.services, this.page) = (services, page);
        IsTabStop = false;
        composer = new PullComposer(services, page);
        Part Of(Func<object?> key, Func<UIElement?> build) { var p = new Part(key, build); return p; }
        var description = Of(() => (page.Detail?.pull.body, editingBody), Description);
        var heading = Of(() => page.Comments.Count, () => ForgeKit.Section(Texts.Pull_Comments, page.Comments.Count == 0 ? "" : $"{page.Comments.Count}"));
        var comments = Of(() => (page.Detail, page.MetaJson, page.ShowBots, page.ShowResolved, page.NewestFirst, editingComment), Comments);
        var reviewers = Of(() => page.Detail, Reviewers);
        var labels = Of(() => page.Detail, Labels);
        var checks = Of(() => page.Detail, Checks);
        var merge = Of(() => page.Detail, () => page.Detail is { } d ? ForgeKit.Section(Texts.Pull_Mergeability, "", ForgeKit.Small(d.mergeability, "AuFg", true).Id("fd.pull.mergeability")) : null);
        var threads = Of(() => string.Join(',', page.Forge.ThreadsOf(page.Project).Select(t => $"{t.id}{t.title}{page.Forge.LinkedPulls(t.id).Contains(page.Number)}")), Threads);
        parts = [description, heading, comments, reviewers, labels, checks, merge, threads];
        var left = Kit.Column(20, description, Kit.Column(8, heading, Filter(), comments), composer);
        var right = Kit.Column(20, reviewers, labels, checks, merge, threads);
        Content = new ScrollViewer { IsTabStop = false, Content = Kit.Line(28, ("*", left), ("260", right)).With(g => { g.MaxWidth = 1100; g.Padding = new Thickness(24); }) }.Id("fd.pull.summary");
    }

    public void Draw()
    {
        foreach (var p in parts) p.Refresh();
        composer.Draw();
    }

    private UIElement? Description()
    {
        if (page.Detail is not { } d) return null;
        var body = d.pull.body;
        if (!editingBody) return ForgeKit.Section(Texts.Pull_Description, "", ForgeKit.Text(services, body.Trim().Length == 0 ? Texts.Pull_NoDescription : body), ForgeKit.Link(Texts.Pull_EditDescription, () => { editingBody = true; Draw(); }).Id("fd.pull.editBody"));
        var box = ForgeKit.Editor(body, "", Texts.Pull_Description, 120, 280).Id("fd.pull.body.field");
        async Task Save() { if (await page.SaveBodyAsync(box.Lines())) { editingBody = false; Draw(); } }
        box.Loaded += (_, _) => box.Focus(FocusState.Programmatic);
        return ForgeKit.Section(Texts.Pull_Description, "", box, Kit.Row(8, SoftButton.Action(Texts.Setting_Cancel, () => { editingBody = false; Draw(); }), SoftButton.Action(Texts.Pull_Save, () => _ = Save(), true).Id("fd.pull.body.save")));
    }

    /// <summary>Beside the comments, not one of them: its menu stays open when they are read again.</summary>
    private SoftButton Filter()
    {
        var filter = ForgeKit.Tiny(AppIcon.Filter, Texts.Pull_FilterComments, () => { }).Id("fd.pull.commentFilter");
        filter.HorizontalAlignment = HorizontalAlignment.Right;
        filter.Does(() => Activity.ShowMenu(filter,
        [
            new("comments.bots", Texts.Pull_BotComments) { Checked = page.ShowBots, Run = () => page.ShowBots = !page.ShowBots },
            new("comments.resolved", Texts.Pull_ResolvedComments) { Checked = page.ShowResolved, Run = () => page.ShowResolved = !page.ShowResolved },
            new("comments.newest", Texts.Pull_NewestFirst) { SeparatorBefore = true, Checked = page.NewestFirst, Run = () => page.NewestFirst = true },
            new("comments.oldest", Texts.Pull_OldestFirst) { Checked = !page.NewestFirst, Run = () => page.NewestFirst = false },
        ], true));
        return filter;
    }

    private StackPanel Comments() => Kit.Column(8, [.. page.Comments.Count == 0 ? [ForgeKit.Small(Texts.Pull_NoComments)] : page.Comments.Select(Comment)]);

    private UIElement Comment(DeskComment c)
    {
        var mine = c.canEdit && c.commentId is not null;
        var actions = CommentParts.Actions(() => page.Quote(c.author, c.body), c.commentId is { } id ? r => _ = page.ReactAsync(id, r) : null, mine ? () => { editingComment = c.commentId; Draw(); } : null,
            c.url is { Length: > 0 } url ? () => page.OpenLink(url) : null, () => _ = page.FixAsync(Texts.Pull_CommentBy.Fill(("author", c.author)), c.body));
        var editor = mine && editingComment == c.commentId
            ? CommentParts.Editor(c.body, async t => { if (await page.SaveCommentAsync(c.commentId!.Value, t)) editingComment = null; Draw(); }, () => { editingComment = null; Draw(); }) : null;
        return CommentParts.Card(services, c.author, c.createdAt, c.body, c.url, actions, editor);
    }

    private UIElement? Reviewers()
    {
        if (page.Detail is not { } d) return null;
        var can = d.rights.write != false;
        var ask = d.isOpen ? ForgeKit.Link(Texts.Pull_RequestReview, () => { }, 11, can).Id("fd.pull.requestReview") : null;
        ask?.Does(() => ReviewerPicker(ask));
        return ForgeKit.Section(Texts.Pull_Reviewers, "", [d.reviewers.Count == 0 ? ForgeKit.Small(Texts.Pull_NoReviews) : null, .. d.reviewers.Select(Reviewer), ask, d.isOpen && !can ? Kit.Text(Texts.Pull_RequestNeedsWrite, 11, "TextDim", wrap: true) : null]);
        UIElement Reviewer(DeskReviewer r)
        {
            var (icon, ink) = r.look switch
            {
                DeskReviewLook.Approved => (AppIcon.CheckCircle, "Done"), DeskReviewLook.ChangesRequested => (AppIcon.FailedCircle, "Removed"), DeskReviewLook.Requested => (AppIcon.Clock, "AuMuted"), _ => (AppIcon.Comment, "AuMuted"),
            };
            var back = Texts.Pull_TakeBackFrom.Fill(("login", r.login));
            return Kit.Line(6, ("Auto", ForgeKit.Mark(icon, 14, Tokens.Brush(ink))), ("*", ForgeKit.Small(r.login, "AuFg")), ("Auto", Kit.Text(r.label, 11, "AuMuted")),
                ("Auto", r.canTakeBack ? ForgeKit.Tiny(AppIcon.Clear, Texts.Pull_TakeBack, () => _ = page.TakeBackAsync(r.login), 10).Named(back) : null));
        }
    }

    private void ReviewerPicker(FrameworkElement at)
    {
        Flyout? menu = null;
        IReadOnlyList<string>? known = null;
        var field = Fields.Text("", Texts.Pull_SearchPeople, double.NaN).Id("fd.pull.reviewer.field");
        var list = Kit.Column(2);
        var ok = SoftButton.Action(Texts.Pull_Request, () => { var who = field.Text.Trim(); menu?.Hide(); if (who.Length > 0) _ = page.RequestReviewAsync(who); }, true, height: 24).Id("fd.pull.reviewer.ok");
        ok.IsEnabled = false;
        void Fill()
        {
            ok.IsEnabled = field.Text.Trim().Length > 0;
            list.Children.Clear();
            if (known is null) { list.Children.Add(Kit.Row(6, ForgeKit.Ring(12), ForgeKit.Small(Texts.Pull_LoadingPeople))); return; }
            var people = page.Candidates(known);
            if (people.Count == 0) list.Children.Add(ForgeKit.Small(Texts.Pull_NoPeople, wrap: true));
            list.Fill(people.Where(p => p.Contains(field.Text.Trim(), StringComparison.OrdinalIgnoreCase)).Select(p => SoftButton.OfRow(ForgeKit.Small(p, "AuFg").Pad(6, 0, 6, 0), () => field.Text = p, 24, 5).Named(p)));
        }
        field.TextChanged += (_, _) => Fill();
        Fill();
        var more = Kit.Text(Texts.Pull_MorePeople, 11, "AuMuted", wrap: true).Shown(false);
        menu = ForgeKit.Popover(at, Kit.Column(8, Kit.Text(Texts.Pull_RequestReview, 12, "Fg", FontWeights.SemiBold), field, new ScrollViewer { Content = list, MaxHeight = 240 }, more,
            Kit.Row(6, SoftButton.Action(Texts.Setting_Cancel, () => menu?.Hide(), height: 24), ok).With(r => r.HorizontalAlignment = HorizontalAlignment.Right)), 236);
        _ = Read();
        async Task Read()
        {
            known = await page.PeopleAsync();
            more.Shown(known.Count >= 100);
            Fill();
        }
    }

    private UIElement? Labels()
    {
        if (page.Detail is not { } d) return null;
        var can = d.rights.triage != false;
        var change = ForgeKit.Link(Texts.Pull_ChangeLabels, () => { }, 11, can).Id("fd.pull.changeLabels");
        change.Does(() => LabelPicker.Show(change, d.pull.labels, page.LabelsAsync, () => "", next => _ = page.ChangeLabelsAsync(next), false));
        return ForgeKit.Section(Texts.List_Labels, "", d.pull.labels.Count == 0 ? ForgeKit.Small(Texts.Pull_NoneYet) : ForgeKit.LabelFlow(d.pull.labels), change, can ? null : Kit.Text(Texts.Pull_LabelsNeedTriage, 11, "TextDim", wrap: true));
    }

    private UIElement? Checks() => page.Detail is not { } d ? null : ForgeKit.Section(Texts.Pull_ChecksTitle, d.checksSummary ?? "",
        [d.checks.Count == 0 ? ForgeKit.Small(Texts.Pull_NoChecks) : null, .. d.checks.Select(c => PullPageView.CheckRow(services, c))]);

    private UIElement Threads()
    {
        var all = page.Forge.ThreadsOf(page.Project);
        bool Has(ThreadView t) => page.Forge.LinkedPulls(t.id).Contains(page.Number);
        var linked = all.Where(Has).ToList();
        return ThreadLinks.Section(Texts.Pull_LinkedThreads, linked, [.. all.Where(t => !Has(t))], all.Count > 0, Texts.Pull_UnlinkThread, Texts.Pull_LinkToThread, null, (id, on) => { page.Forge.LinkPull(id, page.Number, on); page.Tell(); },
            id => services.Shell.Open(id));
    }
}

/// <summary>The threads linked to a pull request or an issue, and the menu that links one more.</summary>
internal static class ThreadLinks
{
    public static StackPanel Section(string title, IReadOnlyList<ThreadView> linked, IReadOnlyList<ThreadView> others, bool any, string unlink, string linkTip, UIElement? extra, Action<string, bool> link, Action<string> open)
    {
        static string Name(ThreadView t) => t.title.Length == 0 ? Texts.Pull_Untitled : t.title;
        var add = ForgeKit.Link(Texts.Pull_LinkToThread, () => { }, 11, any).Tip(linkTip).Id("fd.forge.linkThread");
        add.Does(() => { if (others.Count > 0) Activity.ShowMenu(add, [.. others.Select(t => new ActivityMenuItem("link." + t.id, Name(t)) { Run = () => link(t.id, true) })]); });
        return ForgeKit.Section(title, linked.Count == 0 ? "" : $"{linked.Count}",
            [.. linked.Select(t => Kit.Line(6, ("Auto", Kit.Icon(AppIcon.Chat, 12, "AuMuted")), ("*", ForgeKit.Small(Name(t), "AuFg")), ("Auto", ForgeKit.Tiny(AppIcon.Unlink, unlink, () => link(t.id, false)).Named($"{unlink}, {Name(t)}")))), extra, add]);
    }
}

/// <summary>"Change labels": those of the repository, ticked when the page has them.</summary>
internal static class LabelPicker
{
    /// <param name="search">The one of the issues has a field, and marks the labels that are there.</param>
    public static void Show(FrameworkElement at, IReadOnlyList<ForgeLabel> now, Func<Task<IReadOnlyList<ForgeLabel>>> read, Func<string> failure, Action<IReadOnlyCollection<string>> apply, bool search)
    {
        Flyout? menu = null;
        IReadOnlyList<ForgeLabel>? all = null;
        var before = now.Select(l => l.name).ToHashSet();
        var chosen = new HashSet<string>(before);
        var field = Fields.Text("", Texts.Issue_SearchLabels, double.NaN).Shown(search).Id("fd.labels.field");
        var list = Kit.Column(4);
        var ok = SoftButton.Action(Texts.Pull_Apply, () => { menu?.Hide(); if (!chosen.SetEquals(before)) apply(chosen); }, true, height: 24).Id("fd.labels.ok");
        ok.IsEnabled = false;
        void Fill()
        {
            list.Children.Clear();
            if (all is null) { list.Children.Add(ForgeKit.Ring(14)); return; }
            if (failure() is { Length: > 0 } why)
            {
                list.Children.Add(ForgeKit.Small(Texts.Issue_LabelsUnreadable, "AuFg", true));
                list.Children.Add(Kit.Text(why, 11, "Stop", wrap: true).With(t => t.MaxLines = 3));
            }
            var shown = all.Where(l => l.name.Contains(field.Text.Trim(), StringComparison.OrdinalIgnoreCase)).ToList();
            if (all.Count == 0 && failure().Length == 0) list.Children.Add(ForgeKit.Small(search ? Texts.Issue_NoLabels : Texts.Pull_NoLabels, wrap: true));
            else if (shown.Count == 0 && all.Count > 0) list.Children.Add(ForgeKit.Small(Texts.Issue_NoLabelMatch, wrap: true));
            foreach (var l in shown)
            {
                var tick = ForgeKit.Check("", chosen.Contains(l.name), on => { if (on) chosen.Add(l.name); else chosen.Remove(l.name); ok.IsEnabled = !search || !chosen.SetEquals(before); }, l.name);
                UIElement name = search ? Kit.Row(6, ForgeKit.Dot(Rust.ForgeLabelColor(l.color) ?? Rust.BadgeTint(l.name), 9), ForgeKit.Small(l.name, "AuFg")) : ForgeKit.ForgeChip(l).With(c => c.HorizontalAlignment = HorizontalAlignment.Left);
                list.Children.Add(Kit.Line(8, ("Auto", tick), ("*", name), ("Auto", before.Contains(l.name) ? Kit.Text(Texts.Pull_Applied, 10, "FgMuted") : null)));
            }
            if (search && all.Count >= 200) list.Children.Add(Kit.Text(Texts.Issue_MoreLabels, 11, "AuMuted", wrap: true));
        }
        field.TextChanged += (_, _) => Fill();
        Fill();
        menu = ForgeKit.Popover(at, Kit.Column(8, Kit.Text(Texts.Pull_ChangeLabels, 12, "Fg", FontWeights.SemiBold), field, new ScrollViewer { Content = list, MaxHeight = 240 },
            Kit.Row(6, SoftButton.Action(Texts.Setting_Cancel, () => menu?.Hide(), height: 24), ok).With(r => r.HorizontalAlignment = HorizontalAlignment.Right)), search ? 252 : 236);
        _ = Read();
        async Task Read()
        {
            all = await read();
            ok.IsEnabled = !search && all.Count > 0;
            Fill();
        }
    }
}

/// <summary>The field under the comments: a comment, or a review with the comments of the lines.</summary>
internal sealed partial class PullComposer : UserControl
{
    private readonly PullPage page;
    private readonly AppServices services;
    private readonly TextBox field;
    private readonly Part head, foot, hints, preview;
    private readonly StackPanel all;
    private readonly SoftButton open;
    private bool previewing;
    private string hintText = "";

    public PullComposer(AppServices services, PullPage page)
    {
        (this.services, this.page) = (services, page);
        IsTabStop = false;
        field = ForgeKit.Editor("", Texts.Pull_CommentPlaceholder, Texts.Pull_Composer, 90, 200).Id("fd.pull.composer");
        field.TextChanged += (_, _) =>
        {
            page.ComposerText = field.Lines();
            foot!.Refresh();
            hints!.Refresh();
        };
        field.OnCtrlEnter(Submit);
        head = new Part(() => (page.Reviewing, page.Pending.Count, previewing), Head);
        hints = new Part(() => string.Join('\n', page.Suggestions().Select(s => s.label)) + (hintText = page.ComposerText), Hints);
        preview = new Part(() => previewing ? page.ComposerText : null, Preview);
        foot = new Part(() => (page.Reviewing, page.Pending.Count, page.Verdict, page.Busy, page.Comment.Length > 0, page.IsOpen, page.Status), Foot);
        all = Kit.Column(8, head, hints, field, preview, foot);
        open = SoftButton.Action(Texts.Pull_AddComment, () => page.ComposerOpen = true).Id("fd.pull.addComment").With(b => b.HorizontalAlignment = HorizontalAlignment.Left);
        Content = new Grid { Children = { all, open } };
    }

    public void Draw()
    {
        all.Shown(page.ComposerOpen);
        open.Shown(!page.ComposerOpen);
        if (field.Lines() != page.ComposerText) field.Text = page.ComposerText;
        field.PlaceholderText = page.Reviewing ? Texts.Pull_ReviewPlaceholder : Texts.Pull_CommentPlaceholder;
        field.Named(page.Reviewing ? Texts.Pull_ReviewSummary : Texts.Pull_Composer);
        field.Shown(!previewing);
        foreach (var p in new[] { head, hints, preview, foot }) p.Refresh();
    }

    private void Submit()
    {
        if (page.Reviewing) _ = page.SubmitReviewAsync(); else if (!page.Busy) _ = page.SubmitCommentAsync();
    }

    private UIElement Head()
    {
        var mode = new Segmented([("comment", Texts.Pull_Comment), ("review", page.Pending.Count > 0 ? Texts.Pull_ReviewCount.Fill(("count", page.Pending.Count)) : Texts.Pull_ReviewMode)], page.Reviewing ? "review" : "comment",
            v => services.Post(() => page.Reviewing = v == "review"), Texts.Pull_ComposerMode).Id("fd.pull.composer.mode");
        var view = new Segmented([("write", Texts.Pull_Write), ("preview", Texts.Pull_Preview)], previewing ? "preview" : "write", v => services.Post(() => { previewing = v == "preview"; Draw(); }), Texts.Pull_EditorMode).Id("fd.pull.composer.view");
        return Kit.Line(8, ("Auto", mode), ("*", new Border()), ("Auto", view), ("Auto", ForgeKit.Tiny(AppIcon.Close, Texts.Pull_CloseComposer, () => page.ComposerOpen = false)));
    }

    private UIElement? Hints()
    {
        var found = page.Suggestions();
        if (found.Count == 0) return null;
        var row = new WrapRow(6);
        foreach (var s in found)
        {
            row.Children.Add(new SoftButton { MinHeight = 22, CornerRadius = new CornerRadius(11), Padding = new Thickness(8, 0, 8, 0), MaxWidth = 320, Content = ForgeKit.Small(s.label, "AuFg") }.Colors("AuFgHover", "AuFgHover").Does(() =>
            {
                field.Text = s.text;
                field.SelectionStart = field.Text.Length;
                field.Focus(FocusState.Programmatic);
            }).Named(s.label));
        }
        return row;
    }

    private UIElement? Preview() => !previewing ? null : Kit.Box(ForgeKit.Text(services, page.Comment.Length == 0 ? Texts.Pull_NothingToPreview : page.ComposerText), "ComposerBg", "ComposerBorder", 8, new Thickness(8)).With(b => b.MinHeight = 90);

    private UIElement Foot()
    {
        var (busy, text) = (page.Busy, page.Comment.Length > 0);
        SoftButton Button(string title, Action click, bool enabled, bool main = false) => SoftButton.Action(title, click, main).With(b => b.IsEnabled = enabled);
        if (!page.Reviewing)
        {
            var other = page.IsOpen ? Button(Texts.Pull_CloseWithComment, () => page.AskClose(true), !busy && text) : page.Status == PullStatus.Closed ? Button(Texts.Pull_ReopenWithComment, page.AskReopenWithComment, !busy && text) : null;
            return Kit.Row(8, other, Button(Texts.Pull_Comment, Submit, !busy && text, true).Tip("Ctrl+Enter").Id("fd.pull.comment")).With(r => r.HorizontalAlignment = HorizontalAlignment.Right);
        }
        var verdict = Fields.Picker(page.Verdict, [new("comment", Texts.Pull_Comment), new("approve", Texts.Pull_Approve), new("request_changes", Texts.Pull_RequestChanges)], v => services.Post(() => page.Verdict = v), Texts.Pull_Verdict, false).Id("fd.pull.verdict");
        return Kit.Line(8, ("Auto", verdict), ("*", new Border()), ("Auto", page.Pending.Count > 0 ? Button(Texts.Pull_DiscardPending, () => page.Discard(), !busy) : null),
            ("Auto", Button(Texts.Pull_SubmitReview, Submit, page.CanSubmit, true).Tip("Ctrl+Enter").Id("fd.pull.submitReview")));
    }
}
