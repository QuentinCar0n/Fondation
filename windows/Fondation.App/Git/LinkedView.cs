using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Git;
using Fondation.App.Issues;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using uniffi.fondation_client_core;

namespace Fondation.App.GitViews;

/// <summary>Opens a pull request or an issue on its page, from anywhere (ActivityRoute).</summary>
internal static class ForgeRoute
{
    /// <summary>The number that waits for its page to be there: the url is "" when only the number is known.</summary>
    public static Action<ulong, string>? Pull { get; set; }
    public static Action<ulong>? Issue { get; set; }

    /// <summary>
    /// A clicked link of a pull request: true when the app shows it. Settings > Diffs can send them to the browser,
    /// and Ctrl does it once.
    /// </summary>
    public static bool Take(AppServices services, string url)
    {
        if (!services.Prefs.Bool("pref.pr.openInApp") || ChatViews.RowSurface.Down(Windows.System.VirtualKey.Control) || Rust.PullRequestLinkNumber(url) is not { } number || Pull is null) return false;
        Pull(number, url);
        return true;
    }
}

/// <summary>The surface Linked items: the pull requests and the issues of the thread (PullRequestsSurfaceView, linkedOnly).</summary>
internal sealed partial class LinkedView : UserControl
{
    private readonly AppServices services;
    private readonly LinkedModel model;
    private readonly Part rows, foot;

    public LinkedView(AppServices services, LinkedModel model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = false;
        rows = new Part(() => model.Panel, Rows);
        foot = new Part(() => (model.Panel.footer, model.Panel.restore, model.HasProject), Foot);
        Content = Kit.Stack(0, ("*", new ScrollViewer { Content = rows, IsTabStop = false }), ("Auto", Kit.Rule()), ("Auto", foot));
        this.Id("fd.linked");
        this.While(() => { model.Changed += Draw; model.Appear(); Draw(); }, () => { model.Changed -= Draw; model.Disappear(); });
    }

    private void Draw()
    {
        rows.Refresh();
        foot.Refresh();
    }

    internal static Brush InkOf(ForgeTint tint) => tint switch { ForgeTint.Added => DiffInk.Added, ForgeTint.Removed => DiffInk.Removed, _ => Tokens.Fixed(0xA074C4) };

    /// <summary>The state behind the symbol of the core.</summary>
    private static AppIcon IconOf(string symbol) => symbol switch
    {
        "arrow.triangle.merge" => AppIcon.Merge, "xmark.circle" => AppIcon.PullClosed, "circle.dashed" => AppIcon.PullDraft, "smallcircle.filled.circle" => AppIcon.IssueOpen, "checkmark.circle" => AppIcon.CheckCircle, _ => AppIcon.PullRequest,
    };

    private static TextBlock Title(string text) => Kit.Text(text, 12, "TextMuted", FontWeights.Medium).Heading(2).Pad(16, 10, 16, 4);

    private UIElement Rows()
    {
        var p = model.Panel;
        if (p.pullRequests.Count == 0 && p.issues.Count == 0) return Kit.Text(Texts.Linked_None, 13, "TextMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Center).Pad(0, 40, 0, 0).Id("fd.linked.none");
        return Kit.Column(0, [p.pullRequests.Count > 0 ? Title(Texts.Pulls_Title) : null, .. p.pullRequests.Select(Pull), p.issues.Count > 0 ? Title(Texts.Linked_Issues) : null, .. p.issues.Select(Issue)]);
    }

    private FrameworkElement Pull(PullRequestRow r)
    {
        void Open()
        {
            model.Watch(r.number, null);
            ForgeRoute.Pull?.Invoke(r.number, r.url);
        }
        FrameworkElement? watch = r.hasUpdate
            ? new Border { Height = 16, CornerRadius = new CornerRadius(8), Padding = new Thickness(6, 0, 6, 0), Background = Tokens.Brush("Working", 0.15), Child = Kit.Text(Texts.Linked_Updated, 10.5, "Working", FontWeights.Medium) }
            : r.watched ? Kit.Icon(AppIcon.Eye, 13, "TextMuted").Tip(Texts.Linked_Watching).Named(Texts.Linked_Watching) : null;
        var one = Kit.Line(6, ("Auto", ForgeKit.Mark(IconOf(r.symbol), 14, InkOf(r.tint))), ("Auto", Kit.Text($"#{r.number}", 12, "TextMuted")), ("*", Kit.Text(r.title, 13.5, "Text")), ("Auto", watch),
            ("Auto", r.approved ? Kit.Icon(AppIcon.CheckCircle, 13, "Added").Tip(Texts.Pulls_ReviewApproved).Named(Texts.Pulls_ReviewApproved) : null), ("Auto", ForgeKit.Lines(r.additions, r.deletions, 11.5, 8)));
        var two = Kit.Line(8, ("Auto", Kit.Text(r.author, 12, "TextMuted")), ("*", Kit.Text(Texts.Pulls_Branches.Fill(("head", r.headRef), ("base", r.baseRef)), 11.5, "TextMuted", mono: true)), ("Auto", Kit.Text(r.updatedDay, 12, "TextDim")));
        List<ActivityMenuItem> Menu() =>
        [
            new("l.open", Texts.Linked_OpenDetails) { Icon = AppIcon.PullRequest, Run = Open }, .. Links(r.url),
            new("l.checkout", Texts.Pulls_CopyCheckout) { Icon = AppIcon.Terminal, Run = () => services.Copy($"gh pr checkout {r.number}", "") },
            new("l.watch", r.watched ? Texts.Linked_StopWatching : Texts.Linked_Watch) { Icon = r.watched ? AppIcon.EyeOff : AppIcon.Eye, SeparatorBefore = true, Run = () => model.Watch(r.number, !r.watched) },
            new("l.dismiss", Texts.Linked_Dismiss) { Icon = AppIcon.Clear, Run = () => model.Dismiss(r.number) },
            .. r.linkedByHand ? new ActivityMenuItem[] { new("l.unlink", Texts.Linked_Unlink) { Icon = AppIcon.Unlink, Run = () => model.Unlink(r.number) } } : [],
        ];
        return Line(one, two, $"{r.title}, #{r.number}", "fd.linked.pr." + r.number, r.url, Open, Menu);
    }

    private FrameworkElement Issue(IssueRow r)
    {
        void Open() => ForgeRoute.Issue?.Invoke(r.number);
        var one = Kit.Line(6, ("Auto", ForgeKit.Mark(IconOf(r.symbol), 14, InkOf(r.tint))), ("Auto", Kit.Text($"#{r.number}", 12, "TextMuted")), ("*", Kit.Text(r.title, 13.5, "Text")));
        var labels = Kit.Row(4, [.. r.labels.Select(l => new Border { Height = 16, CornerRadius = new CornerRadius(8), Padding = new Thickness(6, 0, 6, 0), Background = Tokens.Brush("Pill"), Child = Kit.Text(l, 11, "TextMuted") })]);
        var two = Kit.Line(8, ("Auto", Kit.Text(r.author, 12, "TextMuted")), ("*", labels), ("Auto", Kit.Text(r.updatedDay, 12, "TextDim")));
        List<ActivityMenuItem> Menu() =>
        [
            new("l.open", Texts.Linked_OpenDetails) { Icon = AppIcon.IssueOpen, Run = Open }, .. Links(r.url),
            .. r.linked ? new ActivityMenuItem[] { new("l.unlink", Texts.Linked_Unlink) { Icon = AppIcon.Unlink, Run = () => model.UnlinkIssue(r.number) } } : [],
            new("l.start", Texts.Issues_StartThread) { Icon = AppIcon.AddChat, SeparatorBefore = true, Run = () => { if (services.Shell.ActiveProject is { } p) _ = IssueList.StartThreadAsync(services, model.Forge, p.Id, r.number, r.title, r.url); } },
        ];
        return Line(one, two, $"{r.title}, #{r.number}", "fd.linked.issue." + r.number, r.url, Open, Menu);
    }

    private ActivityMenuItem[] Links(string url) =>
        [new("l.host", Texts.List_OpenOnGitHub) { Icon = AppIcon.Open, Run = () => services.OpenLink(url) }, new("l.copy", Texts.List_CopyLink) { Icon = AppIcon.Link, Run = () => services.Copy(url, "") }];

    private static SoftButton Line(UIElement one, UIElement two, string name, string id, string url, Action open, Func<IReadOnlyList<ActivityMenuItem>> menu)
    {
        var b = SoftButton.OfRow(Kit.Column(4, one, two).With(c => c.Padding = new Thickness(16, 8, 16, 8)), open, 44, 0).Tip(url).Named(name, id);
        b.ContextRequested += (_, e) =>
        {
            Activity.Menu(menu()).ShowAt(b, new Microsoft.UI.Xaml.Controls.Primitives.FlyoutShowOptions { Position = e.TryGetPosition(b, out var at) ? at : null });
            e.Handled = true;
        };
        return b;
    }

    private Grid Foot()
    {
        var link = SoftButton.Ghost(Texts.Linked_Link, () => _ = LinkAsync(), AppIcon.Add, 12.5, "Text").Id("fd.linked.link");
        link.IsEnabled = model.HasProject;
        return Kit.Line(8, ("Auto", Kit.Text(model.Panel.footer, 12, "TextMuted").Id("fd.linked.count")), ("*", model.Panel.restore is { } restore ? ForgeKit.Link(restore, model.Restore).Tip(Texts.Linked_RestoreTip).Id("fd.linked.restore") : null), ("Auto", link))
            .With(g => { g.Height = 36; g.Padding = new Thickness(10, 0, 10, 0); });
    }

    private Task LinkAsync() => ForgeKit.FieldAsync(XamlRoot, Texts.Linked_Link, Texts.Linked_FieldText, Texts.Linked_Field, Texts.Linked_LinkButton, check: model.LinkAsync);
}

/// <summary>The surface Pull request: the one of the branch, short (prDetail of PullRequestsSurfaceView).</summary>
internal sealed partial class BranchPullView : UserControl
{
    private readonly AppServices services;
    private readonly LinkedModel model;
    private readonly Part part;
    private string tab = "Summary";

    public BranchPullView(AppServices services, LinkedModel model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = false;
        part = new Part(() => (model.Current, model.Loading && model.Current is null, model.Panel.pullRequests.Find(p => p.number == model.Current?.summary.number)?.watched, tab), Build);
        Content = new ScrollViewer { Content = part, IsTabStop = false };
        this.Id("fd.branchPull");
        this.While(() => { model.Changed += part.Refresh; model.Appear(); part.Refresh(); }, () => { model.Changed -= part.Refresh; model.Disappear(); });
    }

    private UIElement Build()
    {
        if (model.Current is not { } p) return model.Loading ? ForgeKit.Ring().Pad(0, 40, 0, 0) : Kit.Text(Texts.Linked_NoBranch, 13, "TextMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Center).Pad(0, 40, 0, 0).Id("fd.branchPull.none");
        var s = p.summary;
        var host = new SoftButton { MinHeight = 24, Padding = new Thickness(4, 0, 4, 0), Margin = new Thickness(-4, 0, 0, 0), HorizontalAlignment = HorizontalAlignment.Left, Content = Kit.Row(4, Kit.Text($"{p.repository} #{s.number}", 12.5, "TextMuted"), Kit.Icon(AppIcon.Open, 11, "TextMuted")) }
            .Does(() => services.OpenLink(s.url)).Tip(Texts.List_OpenOnGitHub).Named(Texts.List_OpenOnGitHub);
        var more = ForgeKit.Tiny(AppIcon.More, Texts.Pull_MoreTip, () => { }, 14).Id("fd.branchPull.more");
        var watched = model.Panel.pullRequests.Find(x => x.number == s.number)?.watched == true;
        more.Does(() => Activity.ShowMenu(more,
        [
            new("b.approve", Texts.Linked_ApproveMenu) { Run = () => _ = Approve() }, new("b.squash", Texts.Linked_Squash) { Run = () => _ = Merge() },
            new("b.open", Texts.List_OpenOnGitHub) { SeparatorBefore = true, Run = () => services.OpenLink(s.url) }, new("b.refresh", Texts.Pull_Refresh) { Run = () => _ = model.LoadAsync() },
            new("b.copy", Texts.List_CopyLink) { SeparatorBefore = true, Run = () => services.Copy(s.url, "") }, new("b.watch", watched ? Texts.Linked_StopWatching : Texts.Linked_Watch) { Run = () => model.Watch(s.number, !watched) },
        ], true));
        var words = Kit.Text(p.checkoutCommand, 12, "TextMuted", mono: true);
        var mark = Kit.Icon(AppIcon.Copy, 11, "TextMuted");
        var copy = new SoftButton { MinHeight = 22, Padding = new Thickness(4, 0, 4, 0), Content = Kit.Row(4, words, mark) }.Tip(Texts.Linked_CopyCheckout).Named(Texts.Linked_CopyCheckout, "fd.branchPull.checkout");
        copy.Does(() => _ = Copied());
        async Task Copied()
        {
            if (!services.Copy(p.checkoutCommand, "")) return;
            (words.Text, mark.Role) = (Texts.Linked_Copied, AppIcon.Check);
            await Task.Delay(1500);
            (words.Text, mark.Role) = (p.checkoutCommand, AppIcon.Copy);
        }
        var tabs = Kit.Line(8, ("*", new Segmented([("Summary", Texts.Pull_TabSummary), ("Timeline", Texts.Pull_TabTimeline), ("Code", Texts.Pull_TabCode)], tab, v => services.Post(() => { tab = v; part.Refresh(); }), tabs: true).Id("fd.branchPull.tabs")),
            ("Auto", p.allChecksPassed ? Kit.Row(4, Kit.Icon(AppIcon.CheckCircle, 13, "TextMuted"), Kit.Text(Texts.Linked_AllPassed, 12.5, "TextMuted")) : null)).Pad(0, 10, 0, 10);
        var top = Kit.Column(0, Kit.Line(8, ("*", host), ("Auto", more)).Pad(0, 0, 0, 8), Kit.Text(s.title, 16, "TextStrong", FontWeights.SemiBold).Tip(s.title).Heading(1).Id("fd.branchPull.title"),
            Kit.Line(6, ("Auto", Kit.Text(s.author, 13, "Text", FontWeights.Medium)), ("*", Kit.Text(Texts.Linked_UpdatedOn.Fill(("date", s.updatedDay)), 13, "TextMuted")), ("Auto", copy)).Pad(0, 10, 0, 0),
            Kit.Line(6, ("*", Kit.Text(Texts.Linked_Direction.Fill(("base", s.baseRef), ("head", s.headRef)), 12, "TextMuted", mono: true)), ("Auto", ForgeKit.Lines(s.additions, s.deletions, 11.5, 8))).Pad(0, 14, 0, 14), Kit.Rule(inset: -16), tabs, Kit.Rule(inset: -16));
        return Kit.Column(14, top, tab switch { "Timeline" => Timeline(p), "Code" => Code(p), _ => Summary(p) }).With(c => c.Padding = new Thickness(16));
    }

    private StackPanel Summary(PullRequestPage p)
    {
        Grid Fact(AppIcon icon, string label, string value) => Kit.Line(8, ("100", Kit.Row(6, Kit.Icon(icon, 14, "TextMuted"), Kit.Text(label, 13, "TextMuted"))), ("*", Kit.Text(value, 13, "TextMuted", wrap: true)));
        return Kit.Column(12, Fact(AppIcon.People, Texts.Pull_Reviewers, p.reviewers), Fact(AppIcon.Tag, Texts.Linked_LabelsRow, p.labels), Kit.Text(Texts.Pull_Description, 13, "TextMuted").Heading(2).Pad(0, 4, 0, 0), ForgeKit.Text(services, p.description, 14));
    }

    private StackPanel Timeline(PullRequestPage p) => Kit.Column(10, [
        .. p.comments.Select(c => Kit.Column(4, Kit.Text(c.author, 12.5, "Text", FontWeights.Medium), ForgeKit.Text(services, c.body))),
        .. p.checks.Select(c =>
        {
            var row = SoftButton.OfRow(Kit.Line(8, ("Auto", c.passed ? Kit.Icon(AppIcon.CheckCircle, 14, "Added") : Kit.Icon(AppIcon.Clock, 14, "TextMuted")), ("*", Kit.Text(c.name, 13, "Text")), ("Auto", c.url is null ? null : Kit.Icon(AppIcon.Open, 11, "TextMuted"))), () => { if (c.url is { } url) services.OpenLink(url); }, 24, 5).Named(c.name);
            row.IsEnabled = c.url is not null;
            return row;
        }),
        p.emptyTimeline is { } none ? Kit.Text(none, 13, "TextMuted") : null]);

    private StackPanel Code(PullRequestPage p) => Kit.Column(10, Kit.Text(p.changedLines, 13, "TextMuted"),
        SoftButton.Ghost(Texts.Linked_ViewFiles, () => services.OpenLink(p.filesUrl), AppIcon.Open, 13, "Text").With(b => { b.HorizontalAlignment = HorizontalAlignment.Left; b.Margin = new Thickness(-6, 0, 0, 0); }));

    private async Task Merge()
    {
        if (await model.MergeAsync() is not { } why) return;
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = Texts.Linked_MergeFailed, Content = Kit.Text(why, 14, "FgMuted", wrap: true), CloseButtonText = Texts.Git_Ok, DefaultButton = ContentDialogButton.Close, RequestedTheme = ActualTheme };
        await dialog.ShowAsync();
    }

    private async Task Approve()
    {
        if (await ForgeKit.FieldAsync(XamlRoot, Texts.Linked_ApproveTitle, Texts.Linked_ApproveText, Texts.Linked_ApproveField, Texts.Pull_Approve) is not { } text) return;
        // The Mac says nothing when it fails.
        if (await model.ApproveAsync(text) is { } why) services.Toasts.Show(Shell.ToastKind.Error, Texts.Linked_ApproveFailed, why);
    }
}
