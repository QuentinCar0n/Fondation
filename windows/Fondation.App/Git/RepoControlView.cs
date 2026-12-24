using Fondation.App.ChatViews;
using Fondation.App.Controls;
using Fondation.App.Git;
using Fondation.App.Navigation;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.GitViews;

/// <summary>What the views of git and issues share; one for the app.</summary>
internal sealed class GitServices
{
    public GitServices(AppServices services)
    {
        Repo = new RepoModel(services);
        Forge = new ForgeModel(services);
        Pulls = new PullList(services, Forge);
        Linked = new LinkedModel(services, Repo, Forge);
        Diff = new DiffPanelModel(services, Repo);
    }

    public RepoModel Repo { get; }
    public ForgeModel Forge { get; }
    public PullList Pulls { get; }
    public LinkedModel Linked { get; }
    public DiffPanelModel Diff { get; }
}

internal static class GitDialogs
{
    public const string Commit = "git.commit", Publish = "git.publish", CreatePull = "git.createPull", PickPull = "git.pickPull", Conflicts = "git.conflicts";

    /// <summary>A sheet over the window with its title.</summary>
    public static Border Sheet(string title, double width, string id, params UIElement?[] parts) =>
        Kit.Box(Kit.Column(12, [Kit.Text(title, 15, "TextStrong", FontWeights.SemiBold, wrap: true).Heading(1), .. parts]), "Popover", "Hairline", 12, new Thickness(20))
            .With(b => { b.Width = width; Motion.Shadow(b, 48); b.TakesFocus(); }).Named(title, id);

    public static TextBlock Label(string text) => Kit.Text(text, 12, "Text", FontWeights.Medium);

    public static TextBlock Error() => Kit.Text("", 12, "Stop", wrap: true).With(t => { t.IsTextSelectionEnabled = true; AutomationProperties.SetLiveSetting(t, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Assertive); }).Id("fd.git.error");
}

/// <summary>
/// The git actions of the open thread (EnvGitActions): the main one, and the others in a menu. In the advanced
/// interface only. A row of the details of the thread.
/// </summary>
internal sealed partial class RepoControlView : UserControl
{
    private readonly AppServices services;
    private readonly RepoModel repo;
    private readonly Part part, notice;
    private CancellationTokenSource? fading;
    private string said = "";

    public RepoControlView(AppServices services, RepoModel repo)
    {
        (this.services, this.repo) = (services, repo);
        IsTabStop = false;
        part = new Part(() => (repo.StatusJson, repo.RefsJson, repo.Project?.Id, services.Shell.ThreadId, services.Shell.Current?.Full.branch), Build);
        notice = new Part(() => repo.Notice, () => repo.Notice.Length == 0 ? null : Kit.Text(repo.Notice, 11.5, "FgMuted", wrap: true).Pad(10, 2, 10, 4).Id("fd.git.notice"));
        Content = Kit.Column(0, part, notice);
        void Mode(string key) { if (key == SettingsNavViewModelKey) services.Post(Show); }
        this.While(() => { repo.Changed += Draw; services.Prefs.Changed += Mode; Show(); Draw(); _ = repo.RefreshAsync(); }, () => { repo.Changed -= Draw; services.Prefs.Changed -= Mode; });
    }

    private const string SettingsNavViewModelKey = Settings.SettingsNavViewModel.ModeKey;

    private void Show() => this.Shown(Rust.IsAdvancedMode(services.Prefs.State) && repo.Project is not null);

    private void Draw()
    {
        Show();
        part.Refresh();
        notice.Refresh();
        if (repo.Notice == said) return;
        said = repo.Notice;
        fading?.Cancel();
        if (said.Length > 0) _ = Fade((fading = new()).Token);
        async Task Fade(CancellationToken stop)
        {
            try { await Task.Delay(4000, stop); }
            catch (OperationCanceledException) { return; }
            repo.Say("");
        }
    }

    private static AppIcon IconOf(RepoAction action) => action switch
    {
        RepoAction.Init or RepoAction.Commit => AppIcon.Commit, RepoAction.Pull => AppIcon.Refresh, RepoAction.CommitPushPr or RepoAction.CreatePr or RepoAction.CheckoutPr => AppIcon.PullRequest,
        RepoAction.LinkPr => AppIcon.Link, RepoAction.RemoveCheckout => AppIcon.Clear, _ => AppIcon.CloudUpload,
    };

    private Grid Build()
    {
        var c = repo.Control;
        var why = c.primary.reason;
        var main = SoftButton.OfRow(Kit.Line(8, ("Auto", Kit.Icon(c.primary.action == RepoAction.Init ? AppIcon.Commit : AppIcon.CloudUpload, 16)), ("*", Kit.Text(c.primary.title, 13, "Fg"))).With(g => g.Padding = new Thickness(8, 0, 8, 0)), () => Run(c.primary.action), 32)
            .Named(c.primary.title, "fd.git.primary");
        main.IsEnabled = why is null;
        main.Opacity = why is null ? 1 : 0.6;
        AutomationProperties.SetHelpText(main, why ?? "");
        var menu = SoftButton.OfIcon(AppIcon.Expand, Texts.Git_Options, () => { }, 32).Id("fd.git.menu");
        menu.Does(() => Menu(menu, repo.Control));
        // A button that is off gives no tooltip by itself: the place around it does.
        return Kit.Line(0, ("*", new Border { Background = Tokens.Clear, Child = main }.Tip(why ?? c.primary.title)), ("Auto", menu));
    }

    private void Menu(FrameworkElement at, RepoControl c)
    {
        var flyout = Activity.Menu([.. c.menu.Select(r => new ActivityMenuItem("git." + r.action, r.title) { Icon = IconOf(r.action), Disabled = r.reason is not null, Run = () => Run(r.action) })], true);
        for (var i = 0; i < c.menu.Count; i++)
        {
            // The reason is said where it can be read: the tooltip of a line that is off does not open.
            if (c.menu[i].reason is not { } why || flyout.Items[i] is not MenuFlyoutItem item) continue;
            item.Tip(why);
            AutomationProperties.SetHelpText(item, why);
        }
        foreach (var (note, brush) in new[] { (c.otherBranch, (Microsoft.UI.Xaml.Media.Brush)Tokens.Fixed(ForgeKit.Amber)), (c.detachedNote, Tokens.Brush("Stop")) })
        {
            if (note is null) continue;
            if (flyout.Items[^1] is not MenuFlyoutSeparator) flyout.Items.Add(new MenuFlyoutSeparator());
            flyout.Items.Add(new MenuFlyoutItem { Text = note, Foreground = brush, Icon = ForgeKit.Mark(AppIcon.Warning, 14, brush), IsHitTestVisible = false, IsTabStop = false });
        }
        FlyoutHold.Over(at, flyout);
        flyout.ShowAt(at);
    }

    private void Run(RepoAction action) => _ = RunAsync(services, repo, action);

    /// <summary>Does an action of the control, wherever it was asked for.</summary>
    public static async Task RunAsync(AppServices services, RepoModel repo, RepoAction action)
    {
        if (repo.Project is null || services.MainRoot() is not { } root) return;
        var overlays = services.Shell.Overlays;
        string? why = null;
        switch (action)
        {
            case RepoAction.Commit or RepoAction.CommitPush or RepoAction.CommitPushPr: overlays.Show(GitDialogs.Commit, action); break;
            case RepoAction.CreatePr: overlays.Show(GitDialogs.CreatePull); break;
            case RepoAction.Publish: overlays.Show(GitDialogs.Publish); break;
            case RepoAction.CheckoutPr or RepoAction.LinkPr: overlays.Show(GitDialogs.PickPull, action); break;
            // It says by itself why it did not go.
            case RepoAction.Push: await repo.PushAsync(); break;
            case RepoAction.Pull or RepoAction.SyncRef: why = await repo.PullAsync(); break;
            case RepoAction.Init: why = await repo.InitAsync(); break;
            case RepoAction.RemoveCheckout:
                if (await Dialogs.AskAsync(root, repo.Control.removeQuestion, Texts.Git_RemoveCheckoutText, Texts.Git_RemoveCheckout, true)) await repo.RemoveCheckoutAsync();
                break;
        }
        if (why is null) return;
        var dialog = new ContentDialog
        {
            XamlRoot = root, Title = Texts.Git_ActionFailed, Content = new ScrollViewer { MaxHeight = 320, Content = Kit.Text(why.Length > 0 ? why : Texts.Git_ActionFailedText, 14, "FgMuted", wrap: true).With(t => t.IsTextSelectionEnabled = true) },
            CloseButtonText = Texts.Git_Ok, DefaultButton = ContentDialogButton.Close, RequestedTheme = ((FrameworkElement)root.Content).ActualTheme,
        };
        try { await dialog.ShowAsync(); }
        catch (System.Runtime.InteropServices.COMException) { services.Toasts.Show(ToastKind.Error, Texts.Git_ActionFailed, why); }
    }
}

/// <summary>"Commit", "Commit &amp; push", "Commit, push &amp; create PR".</summary>
internal sealed partial class CommitDialog : UserControl
{
    public CommitDialog(AppServices services, CommitModel model, Action close)
    {
        IsTabStop = false;
        var list = Kit.Column(0);
        var count = Kit.Text("", 12, "TextMuted").Id("fd.commit.count");
        var all = ForgeKit.Check(Texts.Commit_IncludeAll, true, model.IncludeAll).Id("fd.commit.all");
        var message = ForgeKit.Editor("", Texts.Commit_Placeholder, Texts.Commit_Message, 64, 130).Id("fd.commit.message");
        message.TextChanged += (_, _) => model.Message = message.Lines();
        var branch = Fields.Text("", Texts.Commit_BranchName, double.NaN, label: Texts.Commit_NewBranchName).Id("fd.commit.branch").Shown(false);
        branch.TextChanged += (_, _) => { if (model.NewBranch is not null) model.NewBranch = branch.Text; };
        var error = GitDialogs.Error();
        var other = SoftButton.Action(Texts.Commit_OnNewBranch, () => { if (model.OnNewBranch()) _ = Commit(); }).Id("fd.commit.newBranch");
        var main = SoftButton.Action(model.Texts.title, () => _ = Main(), true).Id("fd.commit.ok");

        async Task Commit() { if (await model.CommitAsync()) close(); }
        async Task Main()
        {
            if (!model.CanCommit) return;
            if (model.AsksFirst)
            {
                var t = model.Texts;
                var ask = new ContentDialog
                {
                    XamlRoot = XamlRoot, Title = t.guardTitle, Content = Kit.Text(t.guardMessage, 14, "FgMuted", wrap: true), PrimaryButtonText = t.guardContinue, SecondaryButtonText = Texts.Commit_FeatureBranch,
                    CloseButtonText = Texts.Commit_Abort, DefaultButton = ContentDialogButton.Secondary, RequestedTheme = ActualTheme,
                };
                // Three long buttons side by side: the usual width cuts them.
                ask.Resources["ContentDialogMaxWidth"] = 760.0;
                switch (await ask.ShowAsync())
                {
                    case ContentDialogResult.None: return;
                    case ContentDialogResult.Secondary: model.TakeFeatureBranch(); break;
                }
            }
            await Commit();
        }
        void Rows()
        {
            list.Children.Clear();
            foreach (var f in model.Files)
            {
                var tick = ForgeKit.Check("", model.Includes(f.Path), on => model.Include(f.Path, on), Texts.Commit_Include.Fill(("path", f.Path)));
                var open = Texts.Commit_OpenInEditor.Fill(("path", f.Path));
                list.Children.Add(Kit.Line(8, ("Auto", tick), ("*", Kit.Text(f.Path, 12.5, "TextStrong", mono: true).Tip(f.Path)), ("Auto", Kit.Text(f.Status.Trim(), 11, "TextMuted", mono: true)), ("Auto", ForgeKit.Tiny(AppIcon.Open, open, () => model.OpenInEditor(f.Path)))).With(g => g.Height = 26));
            }
        }
        void State()
        {
            count.Text = model.Count;
            all.IsChecked = model.All;
            other.IsEnabled = main.IsEnabled = model.CanCommit;
            error.Text = model.Error;
            error.Shown(model.Error.Length > 0);
            branch.Shown(model.NewBranch is not null);
            if (model.NewBranch is { } name && branch.Text != name) branch.Text = name;
        }
        model.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(CommitModel.Files) || (e.PropertyName == nameof(CommitModel.Included) && list.Children.Count > 0)) Rows();
            State();
        };
        State();
        var place = Kit.Row(6, Kit.Icon(AppIcon.Branch, 14), Kit.Text(model.Branch, 12.5, "TextStrong", FontWeights.Medium), model.OnDefaultBranch ? Kit.Text(Texts.Commit_DefaultBranch, 12, "Stop").With(t => t.Opacity = 0.85) : null);
        Content = GitDialogs.Sheet(model.Texts.title, 520, "fd.commit", place, Kit.Line(8, ("*", all), ("Auto", count)), new ScrollViewer { Content = list.Pad(0, 0, 12, 0), MinHeight = 80, MaxHeight = 200 }, message, branch, error,
            DialogCard.Foot(null, SoftButton.Action(Texts.Setting_Cancel, close), other, main)).OnCtrlEnter(() => _ = Main());
        Loaded += (_, _) => { if (model.Files.Count == 0) _ = model.LoadAsync(); };
    }
}

/// <summary>"Publish repository", in two steps.</summary>
internal sealed partial class PublishDialog : UserControl
{
    public PublishDialog(PublishModel model, Action close)
    {
        IsTabStop = false;
        var body = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
        Content = GitDialogs.Sheet(Texts.Publish_Title, 460, "fd.publish", body);
        UIElement First() => Kit.Column(14, Kit.Text(Texts.Publish_Hint, 12.5, "TextMuted", wrap: true), GitDialogs.Label(Texts.Publish_Provider),
            new Segmented([("github", "GitHub"), ("gitlab", "GitLab"), ("other", Texts.Publish_Other)], model.Provider, v => model.Provider = v, Texts.Publish_Provider).Id("fd.publish.provider"),
            DialogCard.Foot(null, SoftButton.Action(Texts.Setting_Cancel, close), SoftButton.Action(Texts.Publish_Next, () => model.Step = 1, true).Id("fd.publish.next")));
        UIElement Second()
        {
            var name = Fields.Text(model.Repository, model.Placeholder, double.NaN, height: 32, label: Texts.Publish_Repository).Id("fd.publish.repository");
            name.TextChanged += (_, _) => model.Repository = name.Text;
            // The button that was pressed is gone, and the keyboard with it.
            name.Loaded += (_, _) => name.Focus(FocusState.Programmatic);
            var note = Kit.Text(Texts.Publish_PublicNote, 12, "TextMuted").Shown(model.IsPublic);
            var remote = Fields.Text(model.Remote, "origin", double.NaN, label: Texts.Publish_Remote);
            remote.TextChanged += (_, _) => model.Remote = remote.Text;
            var error = GitDialogs.Error();
            var go = SoftButton.Action(Texts.Publish_Next, () => _ = model.PublishAsync(), true).Id("fd.publish.ok");
            void State() { error.Text = model.Error; error.Shown(model.Error.Length > 0); go.IsEnabled = !model.Busy; }
            model.PropertyChanged += (_, _) => State();
            State();
            return Kit.Column(14, GitDialogs.Label(Texts.Publish_Repository), name, GitDialogs.Label(Texts.Publish_Visibility),
                new Segmented([("private", Texts.Publish_Private), ("public", Texts.Publish_Public)], model.IsPublic ? "public" : "private", v => { model.IsPublic = v == "public"; note.Shown(model.IsPublic); }, Texts.Publish_Visibility), note,
                new Expander
                {
                    Header = Texts.Publish_Advanced, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch,
                    Content = Kit.Line(12, ("*", Kit.Column(6, GitDialogs.Label(Texts.Publish_Remote), remote)), ("*", Kit.Column(6, GitDialogs.Label(Texts.Publish_Protocol), new Segmented([("ssh", "SSH"), ("https", "HTTPS")], model.Protocol, v => model.Protocol = v, Texts.Publish_Protocol)))),
                }.Named(Texts.Publish_Advanced), error,
                DialogCard.Foot(SoftButton.Action(Texts.Publish_Back, () => model.Step = 0).With(b => b.HorizontalAlignment = HorizontalAlignment.Left), go));
        }
        UIElement Done() => Kit.Column(14, Kit.Icon(AppIcon.CheckCircle, 26, "Done").With(i => i.HorizontalAlignment = HorizontalAlignment.Center), Kit.Text(model.Done, 13, "Text", wrap: true).With(t => t.TextAlignment = TextAlignment.Center).Id("fd.publish.done"),
            DialogCard.Foot(null, SoftButton.Action(Texts.Publish_Done, close, true)));
        void Show() => body.Content = model.Done.Length > 0 ? Done() : model.Step == 0 ? First() : Second();
        model.PropertyChanged += (_, e) => { if (e.PropertyName is nameof(PublishModel.Step) or nameof(PublishModel.Done)) Show(); };
        Show();
    }
}

/// <summary>"Create PR".</summary>
internal sealed partial class CreatePullDialog : UserControl
{
    public CreatePullDialog(CreatePullModel model, Action close)
    {
        IsTabStop = false;
        var into = Fields.Text("", Texts.CreatePull_BasePlaceholder, 160, label: Texts.CreatePull_Base).Id("fd.createPull.base");
        into.TextChanged += (_, _) => model.Base = into.Text;
        var title = Fields.Text(model.Title, Texts.CreatePull_TitlePlaceholder, double.NaN, height: 32, label: Texts.CreatePull_TitleLabel).Id("fd.createPull.title");
        title.TextChanged += (_, _) => model.Title = title.Text;
        var body = ForgeKit.Editor("", "", Texts.CreatePull_Description, 90, 180).Id("fd.createPull.body");
        body.TextChanged += (_, _) => model.Body = body.Lines();
        var error = GitDialogs.Error();
        var ring = ForgeKit.Ring();
        async Task Create() { if (await model.CreateAsync()) close(); }
        var go = SoftButton.Action(Texts.CreatePull_Title, () => _ = Create(), true).Id("fd.createPull.ok");
        void State()
        {
            (error.Text, go.IsEnabled) = (model.Error, model.CanCreate);
            error.Shown(model.Error.Length > 0);
            ring.Shown(model.Busy);
        }
        model.PropertyChanged += (_, _) => State();
        State();
        var place = Kit.Row(6, Kit.Icon(AppIcon.Branch, 14), Kit.Text(model.Branch, 12.5, "TextStrong", FontWeights.Medium), Kit.Icon(AppIcon.GoForward, 12, "TextMuted"), into);
        Content = GitDialogs.Sheet(Texts.CreatePull_Title, 500, "fd.createPull", place, title, body, ForgeKit.Check(Texts.CreatePull_Draft, false, on => model.Draft = on), error,
            DialogCard.Foot(null, ring, SoftButton.Action(Texts.Setting_Cancel, close), go)).Submits(() => { if (model.CanCreate && FocusState == FocusState.Unfocused && !HasFocus(body)) _ = Create(); });
    }

    private bool HasFocus(UIElement e) => XamlRoot is not null && ReferenceEquals(Microsoft.UI.Xaml.Input.FocusManager.GetFocusedElement(XamlRoot), e);
}

/// <summary>"Link pull request to thread", "Checkout pull request".</summary>
internal sealed partial class PickPullDialog : UserControl
{
    public PickPullDialog(PickPullModel model, Action close)
    {
        IsTabStop = false;
        var field = Fields.Text("", model.Checkout ? Texts.PickPull_Placeholder : Texts.PickPull_Search, double.NaN, height: 32, label: model.Checkout ? Texts.PickPull_Reference : Texts.PickPull_Search).Id("fd.pickPull.field");
        var status = Kit.Text("", 12, "TextMuted", wrap: true).With(t => { t.MaxLines = 3; t.TextTrimming = TextTrimming.CharacterEllipsis; }).Id("fd.pickPull.status");
        var error = GitDialogs.Error();
        var resolving = Kit.Row(6, ForgeKit.Ring(14), Kit.Text(Texts.PickPull_Resolving, 12, "TextMuted"));
        var rows = Kit.Column(0);
        async Task CheckOut() { if (await model.CheckOutAsync()) close(); }
        var go = SoftButton.Action(Texts.PickPull_Checkout, () => _ = CheckOut(), true).Id("fd.pickPull.ok");
        field.TextChanged += (_, _) => { if (model.Query != field.Text) model.Query = field.Text; };
        field.KeyDown += (_, e) => { if (e.Key == Windows.System.VirtualKey.Enter && model.Checkout) { _ = CheckOut(); e.Handled = true; } };
        void State()
        {
            status.Text = model.Status;
            status.Shown(model.Status.Length > 0);
            error.Text = model.Error;
            error.Shown(model.Error.Length > 0);
            resolving.Shown(model.Resolving);
            go.IsEnabled = model.CanCheckOut;
            rows.Children.Clear();
            if (model.LoadError.Length > 0) return;
            foreach (var p in model.Matches)
            {
                var linked = model.IsLinked(p.number);
                var name = (model.Checkout ? Texts.PickPull_CheckoutOne : linked ? Texts.PickPull_Unlink : Texts.PickPull_Link).Fill(("number", p.number));
                var icon = linked && !model.Checkout ? ForgeKit.Mark(AppIcon.Link, 14, Tokens.Brush("Done")) : ForgeKit.Mark(AppIcon.PullRequest, 14, Tokens.Brush(p.isDraft ? "TextMuted" : "Done"));
                rows.Children.Add(SoftButton.OfRow(Kit.Line(8, ("Auto", icon), ("Auto", Kit.Text($"#{p.number}", 12, "TextMuted", mono: true)), ("*", Kit.Text(p.title, 12.5, "TextStrong")), ("Auto", Kit.Text(p.headRef, 11, "TextMuted", mono: true).With(t => t.MaxWidth = 150))).With(g => g.Padding = new Thickness(6, 0, 6, 0)), () =>
                {
                    if (!model.Checkout) { model.ToggleLink(p.number); return; }
                    field.Text = $"#{p.number}";
                    model.Query = field.Text;
                    _ = CheckOut();
                }, 28, 6).Named(name, $"fd.pickPull.{p.number}").State(linked ? "linked" : ""));
            }
        }
        model.PropertyChanged += (_, _) => State();
        State();
        var title = model.Checkout ? Texts.PickPull_CheckoutTitle : Texts.PickPull_LinkTitle;
        Content = GitDialogs.Sheet(title, 480, "fd.pickPull", field, resolving, status, new ScrollViewer { Content = rows, MinHeight = 60, MaxHeight = 260 }, error,
            model.Checkout ? DialogCard.Foot(null, SoftButton.Action(Texts.Setting_Cancel, close), go) : DialogCard.Foot(null, SoftButton.Action(Texts.Publish_Done, close, true)));
        Loaded += (_, _) => { field.Focus(FocusState.Programmatic); if (model.Loading) _ = model.LoadAsync(); };
    }
}
