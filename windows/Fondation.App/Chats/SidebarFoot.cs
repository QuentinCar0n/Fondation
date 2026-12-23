using Fondation.App.Chats;
using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Windows.ApplicationModel.DataTransfer;

namespace Fondation.App.ChatViews;

/// <summary>"Archived 2, Ctrl+Z to undo", for ten seconds, in the foot of the sidebar (SidebarUndoPill).</summary>
public sealed partial class UndoPill : UserControl
{
    public UndoPill(ListContext context)
    {
        IsTabStop = false;
        var (chats, keys) = (context.Chats, context.Services.Keys);
        void Draw()
        {
            if (chats.Undo is not { } undo) { Content = null; return; }
            var key = Texts.Undo_Button.Fill(("key", keys.Hint("thread.undo") ?? "Ctrl+Z"));
            var summary = Kit.Text(undo.Summary, 10.5, "FgMuted");
            var button = new SoftButton { MinHeight = 24, Padding = new Thickness(4, 0, 4, 0), Content = Kit.Row(4, Kit.Icon(AppIcon.CheckCircle, 11), Kit.Text(key, 10.5, "FgMuted")) }
                .Does(() => _ = chats.UndoAsync()).Tip(Texts.Undo_Undo).Named($"{undo.Spoken}, {key}", "fd.sidebar.undo");
            var row = Kit.Row(4, summary, button);
            // Without the room for both, the words go first.
            row.Loaded += (_, _) => summary.Shown(ActualWidth == 0 || row.DesiredSize.Width <= Math.Max(ActualWidth, 170));
            Content = row;
            if (!Motion.Reduced) Motion.FadeIn(row);
        }
        chats.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ChatsViewModel.Undo)) Draw(); };
        Draw();
    }
}

/// <summary>One entry for the pull requests and the issues: the last list shown, and a second click closes it.</summary>
public sealed partial class ActivityButton : UserControl
{
    private const string PullsKey = "pref.nav.prs", IssuesKey = "pref.nav.issues", LastKey = "activity.kind";

    public ActivityButton(AppServices services)
    {
        IsTabStop = false;
        var (shell, prefs) = (services.Shell, services.Prefs);
        bool Here() => shell.Page is PageIds.PullRequests or PageIds.Issues;
        void Open()
        {
            if (Here()) { shell.ClosePage(); return; }
            var issues = prefs.Text(LastKey) == PageIds.Issues ? prefs.Bool(IssuesKey) : !prefs.Bool(PullsKey);
            shell.ShowPage(issues ? PageIds.Issues : PageIds.PullRequests);
        }
        void Draw()
        {
            var (pulls, issues) = (prefs.Bool(PullsKey), prefs.Bool(IssuesKey));
            var words = pulls && issues ? Texts.Activity_Both : pulls ? Texts.Palette_PullRequests : Texts.Palette_Issues;
            this.Shown(pulls || issues);
            Content = SoftButton.OfIcon(AppIcon.PullRequest, words, Open, 32, rest: Here() ? "Fg" : "FooterIcon").Colors(Here() ? "Fg08" : null, "Fg06").Named(words, "fd.sidebar.activity").State(Here() ? "selected" : "");
        }
        void Page(object? _, System.ComponentModel.PropertyChangedEventArgs e)
        {
            if (e.PropertyName != nameof(ShellViewModel.Page)) return;
            if (Here()) prefs.Set(LastKey, shell.Page!);
            Draw();
        }
        void Pref(string key) { if (key is PullsKey or IssuesKey) DispatcherQueue.TryEnqueue(Draw); }
        shell.PropertyChanged += Page;
        prefs.Changed += Pref;
        Draw();
    }
}

/// <summary>In place of a conversation that no connected machine has (ThreadUnavailableView).</summary>
public sealed partial class ThreadUnavailable : UserControl
{
    /// <summary>A thread that was just made is not in the list yet.</summary>
    private static readonly TimeSpan After = TimeSpan.FromSeconds(1.5);

    public ThreadUnavailable(AppServices services)
    {
        IsTabStop = false;
        var shell = services.Shell;
        var open = DialogCard.Button(Texts.Unavailable_Open, () => services.OpenSettings("environments"), true).With(b => b.HorizontalAlignment = HorizontalAlignment.Center).Id("fd.thread.unavailable.open");
        var column = Kit.Column(10, Kit.Icon(AppIcon.MessageFailed, 26).With(i => i.HorizontalAlignment = HorizontalAlignment.Center),
            Kit.Text(Texts.Unavailable_Title, 16, "TextStrong", FontWeights.SemiBold).With(t => t.HorizontalAlignment = HorizontalAlignment.Center).Heading(1),
            Kit.Text(Texts.Unavailable_Detail, 13, "FgMuted", wrap: true).With(t => t.TextAlignment = TextAlignment.Center), open)
            .With(c => { c.MaxWidth = 360; c.VerticalAlignment = VerticalAlignment.Center; });
        Content = new Border { Background = Tokens.Brush("Canvas"), Child = column };
        this.Named(Texts.Unavailable_Title, "fd.thread.unavailable").Shown(false);
        var timer = DispatcherQueue.CreateTimer();
        timer.Interval = After;
        timer.IsRepeating = false;
        bool Missing() => shell.ThreadId is not null && shell.Current is null && services.Core.Shell is not null;
        timer.Tick += (_, _) => this.Shown(Missing());
        void Follow(object? _, System.ComponentModel.PropertyChangedEventArgs e)
        {
            if (e.PropertyName is not (nameof(ShellViewModel.Current) or nameof(ShellViewModel.ThreadId))) return;
            if (!Missing()) this.Shown(false); else if (!timer.IsRunning) timer.Start();
        }
        shell.PropertyChanged += Follow;
        if (Missing()) timer.Start();
    }
}

/// <summary>What asks for the user above the foot of the sidebar: one line, the most urgent (SidebarHealthFooter).</summary>
public sealed partial class HealthLine : UserControl
{
    private readonly ListContext context;
    private readonly SidebarHealth health;
    private readonly DispatcherTimer late = new() { Interval = TimeSpan.FromSeconds(3) };
    private HealthIssue drawn = HealthIssue.None;
    private string said = "";

    public HealthLine(ListContext context, SidebarHealth health)
    {
        (this.context, this.health) = (context, health);
        IsTabStop = false;
        AutomationProperties.SetLiveSetting(this, AutomationLiveSetting.Polite);
        late.Tick += (_, _) => { late.Stop(); Draw(true); };
        var clock = new DispatcherTimer { Interval = TimeSpan.FromSeconds(5) };
        clock.Tick += (_, _) => health.Look();
        this.While(() => { health.Changed += Follow; clock.Start(); Follow(); }, () => { health.Changed -= Follow; clock.Stop(); });
    }

    private void Follow() => Draw(false);

    private void Draw(bool waited)
    {
        var issue = health.Issue;
        var link = context.Services.Shell.Link;
        if (issue == HealthIssue.Connection && link.Phase != LinkPhase.Unavailable && !waited && drawn != HealthIssue.Connection)
        {
            // A short cut is not worth a word: it is told after 3 s.
            if (!late.IsEnabled) late.Start();
            if (drawn != HealthIssue.None) { drawn = HealthIssue.None; Content = null; }
            return;
        }
        if (issue != HealthIssue.Connection) late.Stop();
        var state = $"{issue}:{link}:{health.ProvidersTitle}:{health.Working.Count}";
        if (issue == drawn && state == said) return;
        (drawn, said) = (issue, state);
        Content = issue switch
        {
            HealthIssue.Connection => Connection(link), HealthIssue.Memory => Memory(), HealthIssue.Providers => Providers(), HealthIssue.CheckFailed => CheckFailed(), HealthIssue.Update => Update(), _ => null,
        };
        if (Content is UIElement line && !Motion.Reduced) Motion.FadeIn(line);
    }

    private static Border Banner(string tint, string title, string tip, string id, bool pulse, params UIElement[] ends)
    {
        var dot = new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 6, Height = 6, Fill = Tokens.Brush(tint) };
        if (pulse && !Motion.Reduced) dot.Loaded += (_, _) => Motion.To(dot, "Opacity", 0.35, TimeSpan.FromMilliseconds(900), 1, true).AutoReverse = true;
        return new Border
        {
            MinHeight = 28, Margin = new Thickness(8, 0, 8, 4), CornerRadius = new CornerRadius(8), Background = Tokens.Brush(tint, 0.09), Padding = new Thickness(10, 0, 4, 0),
            Child = Kit.Line(7, ("Auto", dot), ("*", Kit.Text(title, 12, "Text", FontWeights.Medium)), ("Auto", Kit.Row(2, ends))),
        }.Tip(tip).Named(title, id);
    }

    private static SoftButton Action(string title, Action run) => SoftButton.Ghost(title, run, text: "Fg").With(b => b.MinHeight = 22);

    private static SoftButton Close(string tip, Action run) => SoftButton.OfIcon(AppIcon.Close, tip, run, 20, 9);

    private Border Connection(Link link)
    {
        var offline = link.Phase == LinkPhase.Unavailable;
        var words = offline ? Texts.Health_Offline : link.Phase == LinkPhase.Connecting ? Texts.Connection_Connecting : Texts.Connection_ReconnectingShort;
        return Banner(offline ? "Removed" : "Amber", words, link.Detail, "fd.connection.banner", !offline, Action(Texts.Connection_Retry, context.Services.Session.Retry).Named(Texts.Connection_RetryNow));
    }

    private FrameworkElement Memory()
    {
        var banner = Banner("Amber", Texts.Health_MemoryLow, "", "fd.health.memory", true, Kit.Icon(AppIcon.Expand, 9).Pad(4, 0, 6, 0));
        var b = new SoftButton { Padding = new Thickness(0), HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch, Content = banner }.Colors(null, "Fg04").Tip(Texts.Health_MemoryTip).Named(Texts.Health_MemoryLow);
        return b.Does(() =>
        {
            List<ChatMenuItem> items = [new(Texts.Health_MemoryDetail) { Disabled = true }];
            var first = true;
            foreach (var t in health.Working)
            {
                items.Add(new(Texts.Health_ForceStop.Fill(("title", t.title)), "Stop", () => _ = context.Services.Threads.StopAsync(t.id)) { SeparatorBefore = first });
                first = false;
            }
            items.Add(new(Texts.Health_Dismiss, "Close")
            {
                SeparatorBefore = true,
                Items =
                [
                    new(Texts.Health_UntilClear, Run: () => health.DismissMemory(null)), new(Texts.Health_OneHour, Run: () => health.DismissMemory(DateTime.Now.AddHours(1))),
                    new(Texts.Health_Tomorrow, Run: () => health.DismissMemory(DateTime.Today.AddDays(1))),
                ],
            });
            ChatMenuFlyout.Show(b, items);
        });
    }

    private Border Providers() => Banner("Amber", health.ProvidersTitle, "", "fd.health.providers", false,
        Action(Texts.Health_SetUp, () => context.Services.OpenSettings("providers")), Close(Texts.Health_DismissProviders, health.DismissProviders));

    private Border CheckFailed() => Banner("Removed", Texts.Health_CheckFailed, Texts.Health_CheckFailedTip, "fd.health.checkFailed", false,
        Action(Texts.Connection_Retry, () => _ = health.CheckAsync()), Close(Texts.Health_Close, health.DismissFailure));

    private Border Update()
    {
        var restart = Action(Texts.Health_Restart, () => { });
        restart.Click += (_, _) =>
        {
            var flyout = new Flyout { Placement = FlyoutPlacementMode.Top };
            var update = SoftButton.Action(Texts.Health_Update, () => { flyout.Hide(); context.Services.Shell.Overlays.Show(UpdateDialog.Id); }, true);
            flyout.Content = Kit.Column(8, Kit.Text(Texts.Health_Available, 13, "Fg", FontWeights.SemiBold),
                Kit.Text(Texts.Health_AvailableDetail.Fill(("disk", health.DiskVersion), ("running", health.RunningVersion)), 12, "FgMuted", wrap: true),
                Kit.Line(8, ("*", SoftButton.Action(Texts.Health_Later, () => { flyout.Hide(); health.UpdateLater(); }).With(b => b.HorizontalAlignment = HorizontalAlignment.Left)), ("Auto", update))).With(c => c.Width = 252);
            flyout.ShowAt(restart);
        };
        return Banner("Working", Texts.Health_Ready, "", "fd.health.update", false, restart);
    }
}

/// <summary>All is well: a dot at the end of the foot; a click looks for a newer daemon. The advanced interface only.</summary>
public sealed partial class HealthDot : UserControl
{
    public HealthDot(ListContext context, SidebarHealth health)
    {
        IsTabStop = false;
        var dot = new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 6, Height = 6 };
        var ring = new ProgressRing { Width = 12, Height = 12, MinWidth = 0, MinHeight = 0 };
        var b = new SoftButton { Width = 32, Height = 32, Content = new Grid { Children = { dot, ring } } }.Does(() => _ = health.CheckAsync()).Id("fd.sidebar.health");
        Content = b;
        void Draw()
        {
            this.Shown(health.Issue == HealthIssue.None && context.List.Advanced);
            ring.Shown(health.Checking);
            dot.Shown(!health.Checking);
            dot.Fill = Tokens.Brush(context.Services.Shell.Link.Phase == LinkPhase.Connected ? "Done" : "Amber");
            b.Named(health.Checking ? Texts.Health_CheckingLabel : Texts.Health_CheckLabel)
                .Tip(health.Checking ? Texts.Health_Checking : Texts.Health_Connected.Fill(("version", health.RunningVersion), ("memory", context.Services.Facts.Machine?.Memory)));
        }
        void Pref(string key) { if (SidebarViewModel.Follows(key)) DispatcherQueue.TryEnqueue(Draw); }
        this.While(() => { health.Changed += Draw; context.Services.Prefs.Changed += Pref; Draw(); }, () => { health.Changed -= Draw; context.Services.Prefs.Changed -= Pref; });
        Draw();
    }
}

/// <summary>"Update everything": what runs, and the restart of the daemon after a count of 5 seconds.</summary>
public sealed partial class UpdateDialog : UserControl
{
    public const string Id = "chats.update";

    public UpdateDialog(ListContext context, SidebarHealth health, Action close)
    {
        IsTabStop = false;
        var machine = context.Services.Facts.Machine;
        static Grid Line(string title, string value, string note = "") =>
            Kit.Line(6, ("Auto", Kit.Text(title, 13, "Fg")), ("*", note.Length == 0 ? new Border() : Kit.Text(note, 11, "FgMuted")), ("Auto", Kit.Text(value, 12, "FgMuted")));
        var status = new ContentPresenter { HorizontalContentAlignment = HorizontalAlignment.Left };
        var buttons = new ContentPresenter { HorizontalContentAlignment = HorizontalAlignment.Stretch };
        var version = typeof(UpdateDialog).Assembly.GetName().Version?.ToString(3) ?? "";
        var column = Kit.Column(10, Kit.Text(Texts.UpdateAll_Title, 15, "TextStrong", FontWeights.SemiBold).Heading(1), Line(Texts.UpdateAll_App, version),
            Line(Texts.UpdateAll_Server, $"{health.RunningVersion} → {health.DiskVersion ?? "?"}", Texts.UpdateAll_Last), Line(Texts.UpdateAll_Machine, machine?.Name ?? ""));
        foreach (var p in context.Chats.Providers.List) column.Children.Add(Line(p.label, p.version ?? (p.available ? "" : Texts.UpdateAll_NotInstalled)));
        if (health.Working.Count is > 0 and var n) column.Children.Add(Kit.Text(Texts.UpdateAll_Resume.Fill(("count", n)), 12, "FgMuted"));
        column.Children.Add(status);
        column.Children.Add(buttons);
        Content = Kit.Box(column, "Popover", "Hairline", 12, new Thickness(18)).With(b => { b.Width = 380; Motion.Shadow(b, 48); b.TakesFocus(); }).Named(Texts.UpdateAll_Title, "fd.update.dialog");

        void Draw()
        {
            var idle = health.Countdown is null && !health.Restarting;
            var late = health.Restarting && health.Waited >= 2;
            status.Content = health.Countdown is { } left ? Kit.Text(Texts.UpdateAll_Countdown.Fill(("seconds", left)), 12, "Fg", FontWeights.Medium).Digits()
                : late ? Kit.Text(Texts.UpdateAll_NotBack.Fill(("minutes", health.Waited)), 12, "Amber", FontWeights.Medium)
                : health.Restarting ? Kit.Row(6, new ProgressRing { Width = 12, Height = 12, MinWidth = 0, MinHeight = 0 }, Kit.Text(Texts.UpdateAll_Restarting, 12, "FgMuted")) : null;
            var copy = late ? SoftButton.Action(Texts.UpdateAll_Copy, () => context.Services.Copy(health.RelaunchCommand, "")).With(b => b.HorizontalAlignment = HorizontalAlignment.Left) : null;
            buttons.Content = Kit.Line(8, ("*", copy ?? (UIElement)new Border()), ("Auto", SoftButton.Action(idle ? Texts.Setting_Cancel : Texts.UpdateAll_Close, () => { if (!health.Cancel()) close(); })),
                ("Auto", idle ? SoftButton.Action(Texts.UpdateAll_Confirm, health.StartCountdown, true).Id("fd.update.go") : null));
        }
        var clock = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        clock.Tick += (_, _) => { if (health.Tick()) close(); };
        this.While(() => { health.Changed += Draw; clock.Start(); }, () => { health.Changed -= Draw; clock.Stop(); health.Cancel(); });
        Draw();
    }
}

/// <summary>Folders from File Explorer over the sidebar become projects; the frame says so (SidebarFolderDropOverlay).</summary>
public sealed partial class FolderDrop : UserControl
{
    private DateTime told;

    public FolderDrop(ListContext context)
    {
        IsTabStop = false;
        IsHitTestVisible = false;
        var frame = new Border
        {
            Margin = new Thickness(6), CornerRadius = new CornerRadius(10), BorderThickness = new Thickness(1), BorderBrush = Tokens.Brush("Accent", 0.7), Background = Glass.Brush(),
            Child = Kit.Column(8, Kit.Icon(AppIcon.NewFolder, 18, "Fg"), Kit.Text(Texts.Drop_Folders, 13, "Fg")).With(c => { c.HorizontalAlignment = HorizontalAlignment.Center; c.VerticalAlignment = VerticalAlignment.Center; }),
        }.Shown(false).Id("fd.sidebar.drop");
        Content = frame;
        Loaded += (_, _) =>
        {
            if (Tag is not null) return;
            Tag = true;
            DependencyObject at = this;
            while (at is not SidebarView and not null) at = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(at);
            if (at is not SidebarView side) return;
            side.AllowDrop = true;
            side.DragOver += (_, e) =>
            {
                if (!e.DataView.Contains(StandardDataFormats.StorageItems)) return;
                e.AcceptedOperation = DataPackageOperation.Link;
                e.DragUIOverride.IsCaptionVisible = false;
                frame.Shown(true);
            };
            // A row of the list takes the pointer: the frame is for the rest of the column.
            side.DragLeave += (_, _) => frame.Shown(false);
            side.AddHandler(DropEvent, new DragEventHandler((_, _) => frame.Shown(false)), true);
            side.Drop += async (_, e) =>
            {
                if (!e.DataView.Contains(StandardDataFormats.StorageItems)) return;
                foreach (var item in await e.DataView.GetStorageItemsAsync())
                {
                    if (item is Windows.Storage.StorageFolder) await context.Services.Threads.CreateProjectAsync(item.Name, item.Path);
                    else if (DateTime.UtcNow - told > TimeSpan.FromSeconds(1))
                    {
                        told = DateTime.UtcNow;
                        context.Services.Toasts.Show(ToastKind.Info, Texts.Shell_FilesNotProjects, Texts.Shell_FilesNotProjectsDetail);
                    }
                }
                await context.Services.Core.RefreshAsync();
            };
        };
    }
}
