using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.Conversation;

/// <summary>What stands over the first message (TimelineThreadHeader.swift): whose sub-agent the thread is, the setup of its worktree.</summary>
internal sealed partial class ThreadHead : UserControl
{
    private readonly AppServices services;
    private readonly StackPanel column = new() { Spacing = 6 };
    private string drawn = "";

    public ThreadHead(AppServices services)
    {
        this.services = services;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        Content = column;
        this.While(() => { services.Providers.Changed += Draw; services.Facts.Changed += Draw; services.Conversation.Head.Changed += Draw; Draw(); }, () => { services.Providers.Changed -= Draw; services.Facts.Changed -= Draw; services.Conversation.Head.Changed -= Draw; });
        Draw();
    }

    private void Draw()
    {
        var head = services.Conversation.Head;
        var thread = services.Facts.Thread(services.Shell.ThreadId);
        var parent = thread is { parentThreadId: { } id, isSideChat: false } && thread.linkOrigin != "fork" ? services.Facts.Thread(id) : null;
        var setup = head.Setup;
        // Made again only when it says something else: the card has its own folds.
        var account = services.Providers.ThreadAccount(thread?.providerInstanceId);
        var now = $"{account?.label} {parent?.id} {parent?.title} {setup?.phase} {setup?.setupScriptRunning} {thread?.linkOrigin} {string.Join(',', setup?.stages.Select(s => s.id + s.status + s.detail + string.Concat(s.tail)) ?? [])}";
        if (now == drawn) return;
        drawn = now;
        column.Children.Clear();
        if (account is not null) column.Children.Add(new ChatViews.AccountChip(services.Providers, thread!.providerInstanceId, account.label));
        if (thread is { linkOrigin: "workflow" }) column.Children.Add(new AutomationViews.WorkflowChip(services, thread.id));
        if (parent is not null) column.Children.Add(Dividers.Of(AppIcon.Delegated, Texts.Timeline_SubagentOf, parent.title, () => services.Shell.Open(parent.id)));
        if (setup is { phase: "done", setupScriptRunning: true }) column.Children.Add(SetupChip(setup));
        else if (setup is not null && setup.phase != "done") column.Children.Add(new WorktreeSetupCard(setup, services));
        else if (setup is { summary: { } summary }) column.Children.Add(ToolRows.Lifecycle("exclamationmark.triangle", summary, null, null));
        column.Margin = new Thickness(0, 0, 0, column.Children.Count > 0 ? 18 : 0);
    }

    /// <summary>The script still runs after the agent started: a chip, and the steps behind it.</summary>
    private SoftButton SetupChip(WorktreeSetup setup)
    {
        var name = setup.setupScriptName is { Length: > 0 } n ? n : Texts.Setup_AScript;
        var chip = new SoftButton
        {
            MinHeight = 20, Padding = new Thickness(6, 0, 6, 0), HorizontalAlignment = HorizontalAlignment.Right,
            Content = Kit.Row(5, new ProgressRing { Width = 11, Height = 11, MinWidth = 0, MinHeight = 0 }, Kit.Text(Texts.Setup_Background, 11, "TextMuted")),
        }.Named(Texts.Setup_BackgroundLabel.Fill(("name", name)));
        chip.Flyout = new Flyout { Content = new WorktreeSetupCard(setup, services, embedded: true) { Width = 356 } };
        return chip;
    }
}

/// <summary>The steps of a new worktree: fetch, check out, script, agent (WorktreeSetupCard).</summary>
internal sealed partial class WorktreeSetupCard : GroupView
{
    public WorktreeSetupCard(WorktreeSetup s, AppServices services, bool embedded = false)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var head = Kit.Text(s.headline, 13, s.phase == "failed" ? "DiffRed" : "TextMuted");
        var column = Kit.Column(0, head, embedded ? null : Kit.Rule("SurfaceBorder").Pad(0, 8, 0, 4));
        foreach (var stage in s.stages)
        {
            column.Children.Add(Kit.Line(8, ("18", Mark(stage.status)), ("*", Kit.Text(stage.label, 12.5, stage.status == "failed" ? "DiffRed" : "Text")),
                ("Auto", Kit.Text(stage.detail is { Length: > 0 } d ? d : stage.status == "skipped" ? Texts.Setup_Skipped : "", 11, "TextMuted"))).Pad(0, 4, 0, 4).Named($"{stage.label} · {stage.detail ?? stage.status}"));
            if (stage.id == "setup-script" && stage.status is "failed" or "running" && stage.tail.Count > 0)
            {
                column.Children.Add(Kit.Box(Kit.Column(0, [.. stage.tail.TakeLast(4).Select(l => Kit.Text(l, 10.5, stage.status == "failed" ? "DiffRed" : "TextMuted", mono: true))]), "WarmCode", radius: 6, padding: new Thickness(10, 6, 10, 6)).Pad(26, 0, 0, 4));
            }
        }
        if (s.phase == "failed" && s.error is { Length: > 0 } error) column.Children.Add(Kit.Text(error, 11, "TextMuted", wrap: true).With(t => t.IsTextSelectionEnabled = true).Pad(26, 0, 0, 0));
        column.Children.Add(Actions(s, services, column));
        Content = embedded ? column : Kit.Box(column, "WarmCard", "SurfaceBorder", 10, new Thickness(12));
        this.Named(Texts.Setup_Name, "fd.thread.setup");
    }

    private static StackPanel Actions(WorktreeSetup s, AppServices services, StackPanel column)
    {
        var details = new Grid { ColumnSpacing = 12, RowSpacing = 3, Margin = new Thickness(26, 4, 0, 0), ColumnDefinitions = { new() { Width = GridLength.Auto }, new() } }.Shown(false);
        foreach (var (name, value) in new[] { (Texts.Setup_Branch, s.branch), (Texts.Setup_Base, s.baseRef), (Texts.Setup_Path, s.worktreePath), (Texts.Setup_Script, s.setupScriptCommand) })
        {
            if (value is not { Length: > 0 }) continue;
            details.RowDefinitions.Add(new() { Height = GridLength.Auto });
            var (a, b) = (Kit.Text(name, 11, "TextMuted"), Kit.Text(value, 11, "Text", mono: true).With(t => t.IsTextSelectionEnabled = true));
            foreach (var cell in new[] { a, b }) Grid.SetRow(cell, details.RowDefinitions.Count - 1);
            Grid.SetColumn(b, 1);
            details.Children.Add(a);
            details.Children.Add(b);
        }
        static SoftButton Button(AppIcon icon, string title, Action run) => new SoftButton
        {
            Height = 22, Padding = new Thickness(6, 0, 6, 0), Content = Kit.Row(4, Kit.Icon(icon, 11), Kit.Text(title, 11.5, "TextMuted", FontWeights.Medium)),
        }.Does(run).Named(title);
        SoftButton more = null!;
        more = Button(AppIcon.Next, Texts.Setup_Details, () =>
        {
            var open = details.Visibility == Visibility.Collapsed;
            details.Shown(open);
            Motion.Turn(((StackPanel)more.Content).Children[0], open ? 90 : 0);
            more.State(open ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
        });
        var script = s.stages.Find(x => x.id == "setup-script");
        var row = Kit.Row(2, more, script is not null && script.status != "pending" ? Button(AppIcon.Terminal, Texts.Setup_Terminal, () => services.Commands.Run("terminal.open")) : null,
            s.phase == "running" ? Button(AppIcon.Laptop, Texts.Setup_Local, () => _ = services.Conversation.Head.WorkLocallyAsync()) : null,
            s.phase == "running" ? Button(AppIcon.Close, Texts.Setup_Cancel, () => services.Commands.Run("thread.stop")).Named(Texts.Setup_CancelLabel) : null).Pad(20, 4, 0, 0);
        return Kit.Column(0, row, details);
    }

    private static FrameworkElement Mark(string status) => status switch
    {
        "done" => Kit.Icon(AppIcon.Check, 12, "TextMuted"),
        "running" => new ProgressRing { Width = 12, Height = 12, MinWidth = 0, MinHeight = 0 },
        "failed" => Kit.Icon(AppIcon.Close, 12, "DiffRed"),
        "skipped" => Kit.Icon(AppIcon.Minus, 12, "TextMuted"),
        "warning" => Kit.Icon(AppIcon.Warning, 12, "Amber"),
        _ => Kit.Icon(AppIcon.NoProject, 12, "TextMuted").With(i => i.Opacity = 0.4),
    };
}

/// <summary>"Workspace folder missing", among what stands above the composer (MacMissingWorkspaceCard).</summary>
internal sealed partial class MissingFolderCard : UserControl
{
    public MissingFolderCard(AppServices services)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var head = services.Conversation.Head;
        void Draw()
        {
            this.Shown(head.Folder is { Exists: false });
            if (head.Folder is not { Exists: false } f) return;
            var agent = services.Facts.Thread(services.Shell.ThreadId) is { parentThreadId: not null } t && t.linkOrigin != "fork";
            var check = Rows.Link(head.CheckingFolder ? Texts.Folder_Checking : Texts.Folder_Check, () => _ = head.CheckFolderAsync());
            check.IsEnabled = !head.CheckingFolder;
            var card = Kit.Column(8, Kit.Text(Texts.Folder_Missing, 13, "Amber", FontWeights.Medium).Heading(2),
                Kit.Text(f.Path, 11, "Amber", wrap: true, mono: true).With(x => x.IsTextSelectionEnabled = true),
                new WrapRow(8).Fill([agent ? null : SoftButton.Action(f.ChangesProject ? Texts.Folder_ChangeProject : Texts.Folder_Choose, () => _ = new FolderDialog(XamlRoot, services, f).ShowAsync(), height: 24),
                    agent ? null : SoftButton.Action(Texts.Folder_NoProject, () => _ = head.WithoutProjectAsync(), height: 24), check]));
            Content = new Border
            {
                Padding = new Thickness(12), CornerRadius = new CornerRadius(10), Background = Tokens.Brush("Amber", 0.08), BorderBrush = Tokens.Brush("Amber", 0.30), BorderThickness = new Thickness(1), Child = card,
            }.Id("fd.thread.folderMissing");
        }
        head.Changed += Draw;
        Draw();
    }
}

/// <summary>The folders of the machine, to give the thread another one (MacWorkspaceFolderSheet).</summary>
internal sealed class FolderDialog(XamlRoot root, AppServices services, ThreadFolder folder)
{
    public async Task ShowAsync()
    {
        var head = services.Conversation.Head;
        var path = Fields.Text("", Texts.Folder_Placeholder, double.NaN, mono: true, label: Texts.Folder_Path);
        var list = new StackPanel();
        var problem = Kit.Text("", 12, "Removed", wrap: true).Shown(false);
        var dialog = new ContentDialog
        {
            XamlRoot = root, Title = folder.ChangesProject ? Texts.Folder_ChangeProject : Texts.Folder_ChooseTitle, RequestedTheme = ((FrameworkElement)root.Content).ActualTheme,
            PrimaryButtonText = Texts.Folder_Use, CloseButtonText = Texts.Common_Cancel, DefaultButton = ContentDialogButton.Primary, IsPrimaryButtonEnabled = false,
            Content = Kit.Column(10, Kit.Text(services.Facts.Machine?.Name is { Length: > 0 } n ? n : Texts.Folder_Environment, 12, "FgMuted"), problem, path, Kit.Text(Texts.Folder_Browse, 11, "FgMuted", FontWeights.SemiBold),
                new ScrollViewer { Height = 220, Content = list }).With(c => c.Width = 428),
        };
        var asked = 0;
        async Task Browse(string at)
        {
            var mine = ++asked;
            var found = await head.BrowseAsync(at);
            if (mine != asked) return;
            list.Children.Clear();
            if (found is null) return;
            if (at.Length == 0 && path.Text.Length == 0) path.Text = found.Path;
            if (!found.Exists) { list.Children.Add(Kit.Text(Texts.Folder_NotThere, 12, "FgMuted")); return; }
            void Row(string name, string to) => list.Children.Add(SoftButton.OfRow(Kit.Row(8, Kit.Icon(AppIcon.Folder, 13), Kit.Text(name, 12, "Text")), () => path.Text = to, 26, 6).With(b => b.Padding = new Thickness(8, 0, 8, 0)).Named(name));
            if (found.Parent is { } up && up != found.Path) Row("..", up);
            foreach (var (name, to) in found.Entries) Row(name, to);
        }
        path.TextChanged += (_, _) => { dialog.IsPrimaryButtonEnabled = path.Text.Trim().Length > 0; _ = Browse(path.Text.Trim()); };
        dialog.PrimaryButtonClick += async (_, e) =>
        {
            var wait = e.GetDeferral();
            (dialog.IsPrimaryButtonEnabled, dialog.PrimaryButtonText) = (false, Texts.Folder_Saving);
            var why = await head.UseFolderAsync(path.Text);
            (dialog.IsPrimaryButtonEnabled, dialog.PrimaryButtonText) = (true, Texts.Folder_Use);
            problem.Text = why;
            problem.Shown(why.Length > 0);
            e.Cancel = why.Length > 0;
            wait.Complete();
        };
        dialog.Opened += (_, _) => _ = Browse("");
        try { await dialog.ShowAsync(); }
        catch (System.Runtime.InteropServices.COMException) { }
    }
}
