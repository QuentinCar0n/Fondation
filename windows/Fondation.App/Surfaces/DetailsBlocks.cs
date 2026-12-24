using System.Globalization;
using Fondation.App.Composer;
using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Navigation;
using Fondation.App.Platform;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;
using Rows = Fondation.App.Conversation.Rows;

namespace Fondation.App.Surfaces;

/// <summary>The blocks of the card "Thread details", each by the id the core gives it (PanelExtras.swift).</summary>
internal sealed class DetailsBlocks(AppServices services, DetailsModel model, Action again)
{
    private const int MostServers = 4, MostRepositories = 3, MostTasks = 5;
    private int servers = MostServers;
    private bool allRepositories, agentsOpen = true, tasksOpen, allTasks;

    /// <summary>What a block says now: it is made again when that changes.</summary>
    public string StateOf(string id) => id switch
    {
        "environment" => $"{services.Shell.MachineName} {model.Folder} {model.IsDraft} {model.NewWorktree} {model.PreviousPicked}",
        "openIn" => model.Remote ?? "",
        "scripts" => string.Join(';', model.Scripts),
        "branch" => $"{model.Branch} {model.PullRequest} {string.Join(';', model.Issues)}",
        "git" => $"{model.Has("gitActions")} {model.Has("changes")} {model.ChangesAgainst} {model.Thread?.diffAdded} {model.Thread?.diffRemoved}",
        "repositories" => $"{services.Shell.ActiveProject?.Name} {model.Branch} {string.Join(';', model.Repositories)} {allRepositories}",
        "servers" => $"{string.Join(';', model.Servers)} {servers}",
        "automations" => string.Join(';', model.Automations),
        "relationships" => $"{model.Has("lineage")} {model.Has("sideChats")} {model.Parent?.title} {agentsOpen} {string.Join(';', model.Agents.Concat(model.SideChats).Select(a => $"{a.id} {a.title} {a.status} {Status(a)}"))}",
        "tasks" => $"{tasksOpen} {allTasks} {string.Join(';', model.Tasks.Select(t => t.title + t.state))}",
        "context" => model.Thread?.modelId ?? "",
        "usage" => model.Thread?.providerInstanceId ?? "",
        _ => "",
    };

    public FrameworkElement Of(string id) => id switch
    {
        "environment" => Environment(),
        "openIn" => OpenIn(),
        "scripts" => Scripts(),
        "branch" => Branch(),
        "git" => Git(),
        "repositories" => Repositories(),
        "servers" => Servers(),
        "automations" => Automations(),
        "relationships" => Lineage(),
        "tasks" => Tasks(),
        "usage" => Filled(Slot.DetailsUsage, () => Meter(Texts.Details_Usage, Texts.Details_NoLimits)),
        "context" => Meter(Texts.Details_Context, model.Thread?.modelId ?? Texts.Details_NoModel),
        "machineLoad" => new LoadBlock(),
        _ => new Border(),
    };

    // The parts

    /// <summary>A row of 32: an icon of 18, a title and what it adds, something at its end.</summary>
    private static SoftButton Row(FrameworkElement? icon, string title, string? detail, Action run, string id, UIElement? end = null, string? name = null)
    {
        if (icon is not null) (icon.HorizontalAlignment, icon.VerticalAlignment) = (HorizontalAlignment.Center, VerticalAlignment.Center);
        var words = Kit.Line(6, ("Auto", Kit.Text(title, 13, "ControlFg", FontWeights.Medium).With(t => t.MaxWidth = 190)), ("*", detail is null ? null : Kit.Text(detail, 13, "FgMuted", FontWeights.Medium)));
        var line = Kit.Line(8, ("18", icon), ("*", words), ("Auto", end));
        line.Padding = new Thickness(10, 0, 8, 0);
        return SoftButton.OfRow(line, run, 32).Named(name ?? (detail is null ? title : $"{title}, {detail}"), id);
    }

    private static SoftButton Small(AppIcon icon, string tip, Action run, string id, double width = 32, double size = 14, double height = 32) =>
        new SoftButton { Width = width, Height = height, CornerRadius = new CornerRadius(8), Content = Kit.Icon(icon, size) }.Colors(null, "FgHover").Does(run).Tip(tip).Named(tip, id);

    private static Grid Beside(FrameworkElement row, params FrameworkElement?[] buttons) => Kit.Line(0, [("*", row), .. buttons.Select(b => ("Auto", (UIElement?)b))]);

    private static Grid Head(string title, FrameworkElement? end = null) =>
        Kit.Line(6, ("*", Kit.Text(title, 12, "FgMuted", FontWeights.Medium).Heading(3)), ("Auto", end)).With(g => { g.Height = 26; g.Padding = new Thickness(10, 0, 4, 0); });

    private static SoftButton More(bool open, string title, Action run, string id) => Row(Kit.Icon(open ? AppIcon.ShowLess : AppIcon.ShowMore, 12), title, null, run, id);

    private FrameworkElement Filled(Slot slot, Func<FrameworkElement?> other)
    {
        var views = services.Registry.Make(slot);
        return views.Count > 0 ? Kit.Column(0, [.. views]) : other() ?? new Border();
    }

    private static void Menu(FrameworkElement at, IReadOnlyList<ActivityMenuItem> items) => Activity.ShowMenu(at, items, trailing: true);

    private static void Context(FrameworkElement at, Func<IReadOnlyList<ActivityMenuItem>> items) => at.ContextRequested += (_, e) =>
    {
        if (items() is not { Count: > 0 } list) return;
        e.Handled = true;
        Activity.ShowMenu(at, list);
    };

    private void OpenFolder(string? folder)
    {
        if (folder is null || model.Remote is not null || !services.OpenFile(folder)) WindowsFiles.Beep();
    }

    // Workspace

    private Grid Environment()
    {
        var machine = model.Remote ?? (System.Environment.MachineName is { Length: > 0 } pc ? pc : services.Shell.MachineName);
        var mode = model.Thread?.worktreePath is { Length: > 0 } ? Texts.Details_Worktree : model.NewWorktree ? Texts.Workspace_New : Texts.Workspace_Current;
        var row = Row(Kit.Icon(AppIcon.Laptop, 18), machine, null, () => OpenFolder(services.Shell.ActiveProject?.RootPath), "fd.envcard.environment", Kit.Icon(AppIcon.Folder, 16), Texts.Details_RunContext.Fill(("machine", machine), ("mode", mode)));
        Context(row, () => model.Folder is not { } folder ? [] : [
            new("copy", Texts.Details_CopyFullPath) { Run = () => services.Copy(folder, "") },
            new("open", Texts.Details_OpenExplorer) { Run = () => OpenFolder(folder), Disabled = model.Remote is not null },
        ]);
        SoftButton more = null!;
        more = Small(AppIcon.ShowMore, Texts.Details_RunOn, () => Menu(more, RunOn(machine)), "fd.envcard.runOn");
        return Beside(row, more);
    }

    private List<ActivityMenuItem> RunOn(string machine)
    {
        var draft = model.IsDraft;
        var list = new List<ActivityMenuItem>
        {
            new("title", Texts.Details_RunOn) { Disabled = true },
            new("here", machine) { Checked = !model.AutoBalance, Run = () => model.AutoBalance = false },
        };
        list.AddRange((services.Chats?.Chats.Machines ?? []).Select(m => new ActivityMenuItem("peer." + m.Id, m.Name) { Disabled = true }));
        list.Add(new("balance", Texts.Details_AutoBalance) { Checked = model.AutoBalance, Run = () => model.AutoBalance = !model.AutoBalance });
        list.Add(new("add", Texts.Details_AddMachine) { Run = () => services.OpenSettings("connections") });
        list.Add(new("workspace", Texts.Workspace_Title) { SeparatorBefore = true, Disabled = true });
        list.Add(new("checkout", model.Thread?.worktreePath is { Length: > 0 } ? Texts.Details_CurrentWorktree : Texts.Workspace_Current) { Checked = !model.NewWorktree && !model.PreviousPicked, Disabled = !draft, Run = () => model.SetWorktree(false) });
        list.Add(new("worktree", Texts.Workspace_New) { Checked = model.NewWorktree && !model.PreviousPicked, Disabled = !draft, Run = () => model.SetWorktree(true) });
        if (model.Previous is { } previous) list.Add(new("previous", Texts.Workspace_Previous.Fill(("branch", previous.Branch))) { Checked = model.PreviousPicked, Run = model.PickPrevious });
        return list;
    }

    private Grid OpenIn()
    {
        var hint = model.Remote is { } far ? far.Length > 0 ? Texts.Details_NoSsh.Fill(("name", far)) : Texts.Details_NoSshHere : null;
        var row = Row(new VectorIcon(Vectors.VsCode), Texts.Details_OpenCode, null, () => _ = model.OpenEditorAsync(), "fd.envcard.editor").Tip(hint ?? services.Keys.WithHint(Texts.Details_OpenCode, "editor.openFavorite"));
        (row.IsEnabled, row.Opacity) = (hint is null, hint is null ? 1 : 0.5);
        SoftButton more = null!;
        more = Small(AppIcon.ShowMore, Texts.Details_ChooseEditor, () => Menu(more, hint is not null ? [new("none", hint) { Disabled = true }] : [
            new("code", "VS Code") { Value = services.Keys.Hint("editor.openFavorite") ?? "", Icon = AppIcon.Code, Run = () => _ = model.OpenEditorAsync() },
            new("explorer", Texts.Details_Explorer) { Icon = AppIcon.Folder, Run = () => OpenFolder(services.Shell.ActiveProject?.RootPath) },
            new("terminal", Texts.Details_Terminal) { Icon = AppIcon.Terminal, Run = () => WindowsFiles.OpenTerminal(services.Shell.ActiveProject?.RootPath) },
        ]), "fd.envcard.chooseEditor");
        return Beside(row, more);
    }

    private FrameworkElement Scripts()
    {
        void Add() => services.Commands.Run("script.add");
        void Edit(ProjectScript s) { if (services.Shell.ActiveProject is { } p) services.Shell.Overlays.Show(ComposerDialogs.Action, new ScriptRequest(p.Id, s)); }
        if (model.Scripts is not [var first, ..] scripts) return Row(Kit.Icon(AppIcon.Add, 14), Texts.Details_AddScript, null, Add, "fd.envcard.addScript");
        string EditOf(ProjectScript s) => Texts.Details_EditOf.Fill(("name", s.Name));
        var key = first.Keybinding is { Length: > 0 } k ? Kit.Text(Rust.KeybindingLabel(k), 12, "FgMuted", FontWeights.Medium) : null;
        var row = Row(Kit.Icon(AppIcon.Terminal, 16), first.Name, null, () => model.Run(first), "fd.envcard.script", key, Texts.Details_RunScript.Fill(("name", first.Name)));
        Context(row, () => [new("edit", EditOf(first)) { Run = () => Edit(first) }, new("delete", Texts.Details_DeleteAction) { Destructive = true, Run = () => model.RemoveScript(first) }]);
        SoftButton more = null!;
        more = Small(AppIcon.ShowMore, Texts.Details_ScriptActions, () =>
        {
            var list = new List<ActivityMenuItem> { new("title", Texts.Details_ProjectActions) { Disabled = true } };
            list.AddRange(scripts.Select(s => new ActivityMenuItem("run." + s.Id, s.Name) { Run = () => model.Run(s) }));
            list.AddRange(scripts.Select((s, i) => new ActivityMenuItem("edit." + s.Id, EditOf(s)) { SeparatorBefore = i == 0, Run = () => Edit(s) }));
            list.Add(new("add", Texts.Details_AddAction) { Run = Add });
            var (file, found) = model.Importable;
            if (found.Count > 0) list.Add(new("file", file) { SeparatorBefore = true, Disabled = true });
            list.AddRange(found.Select(s => new ActivityMenuItem("import." + s.Name, Texts.Details_Import.Fill(("name", s.Name))) { Run = () => model.Import(s) }));
            Menu(more, list);
        }, "fd.envcard.scriptActions");
        return Beside(row, more);
    }

    // Version control

    private StackPanel Branch()
    {
        SoftButton row = null!;
        row = Row(Kit.Icon(AppIcon.Branch, 16), model.Branch, null, () =>
        {
            var flyout = new Flyout { Placement = Microsoft.UI.Xaml.Controls.Primitives.FlyoutPlacementMode.BottomEdgeAlignedRight };
            flyout.Content = new BranchList(model.Project.Branches, model.Branch, b => { flyout.Hide(); _ = model.Project.SwitchAsync(b); }, b => { flyout.Hide(); _ = model.Project.SwitchAsync(b, true); });
            flyout.ShowAt(row);
        }, "fd.envcard.branch", Kit.Icon(AppIcon.ShowMore, 14), Texts.Branch_Label.Fill(("branch", model.Branch)));
        var column = Kit.Column(0, row);
        if (model.PullRequest is { } pr) column.Children.Add(PullRequest(pr));
        foreach (var i in model.Issues)
        {
            column.Children.Add(Row(Rows.Symbol(i.Open ? "circle.circle" : "checkmark.circle", 14, "FgMuted"), $"#{i.Number}", i.Title, () => services.Shell.ShowPage(PageIds.Issues, i.Number.ToString(CultureInfo.InvariantCulture)), "fd.envcard.issue", null, Texts.Details_Issue.Fill(("n", i.Number), ("title", i.Title))));
        }
        return column;
    }

    private Grid PullRequest(PullRequestFacts pr)
    {
        var icon = Kit.Icon(AppIcon.PullRequest, 15);
        if (!pr.IsDraft) icon.Foreground = Tokens.Brush("Added");
        var row = Row(icon, $"#{pr.Number}", pr.Title, () => services.Shell.ShowPage(PageIds.PullRequests, pr.Number.ToString(CultureInfo.InvariantCulture)), "fd.envcard.pr", null, Texts.Details_PullRequest.Fill(("n", pr.Number), ("title", pr.Title)));
        async Task MergeAsync()
        {
            // What is merged is what was seen: the head of the moment the question is asked.
            var head = await model.Project.HeadOfAsync(pr.Number);
            if (await Dialogs.AskAsync(row.XamlRoot, Texts.Details_MergeAsk.Fill(("n", pr.Number)), "", Texts.Details_Merge)) await model.Project.MergeAsync(pr.Number, head);
        }
        SoftButton more = null!;
        more = Small(AppIcon.More, Texts.Details_PullActions, () =>
        {
            var list = new List<ActivityMenuItem>();
            if (pr.Review == "CHANGES_REQUESTED") list.Add(new("fix", Texts.Details_Fix) { Run = () => _ = model.FixAsync(pr), Disabled = model.IsDraft });
            list.Add(new("resolve", Texts.Details_Resolve) { Run = () => services.OpenLink(pr.Url + "/conflicts") });
            list.Add(pr.IsDraft ? new("ready", Texts.Details_Ready) { Run = () => services.OpenLink(pr.Url) } : new("merge", Texts.Details_Merge) { Run = () => _ = MergeAsync() });
            list.Add(new("stop", Texts.Details_StopWatching.Fill(("n", pr.Number))) { SeparatorBefore = true, Run = () => model.StopWatching(pr.Number) });
            Menu(more, list);
        }, "fd.envcard.prActions", 28);
        return Beside(row, more);
    }

    private StackPanel Git()
    {
        var column = Kit.Column(0);
        if (model.Has("gitActions")) column.Children.Add(Filled(Slot.DetailsGit, () => null));
        if (!model.Has("changes")) return column;
        TextBlock Count(string text) => Kit.Text(text, 12, "FgMuted", mono: true);
        var counts = Kit.Row(7, Count($"+{model.Thread?.diffAdded ?? 0}"), Count($"-{model.Thread?.diffRemoved ?? 0}")).Pad(0, 0, 3, 0);
        column.Children.Add(Row(Kit.Icon(AppIcon.Diff, 16), Texts.Panel_Changes, model.ChangesAgainst, () => model.OpenSurface("diff"), "fd.diff.open", counts, Texts.Details_OpenDiff));
        return column;
    }

    private StackPanel Repositories()
    {
        async Task AddAsync() { if (await services.PickFolderAsync() is { } folder) model.AddRepository(folder); }
        var column = Kit.Column(0, Head(Texts.Details_Repositories, Small(AppIcon.Add, Texts.Details_OtherRepositories, () => _ = AddAsync(), "fd.envcard.addRepository", 22, 12, 22)));
        if (services.Shell.ActiveProject is { } p) column.Children.Add(Row(Kit.Icon(AppIcon.Folder, 15), p.Name, model.Branch, () => { }, "fd.envcard.repository"));
        var all = model.Repositories;
        foreach (var folder in allRepositories ? all : all.Take(MostRepositories))
        {
            var row = Row(Kit.Icon(AppIcon.Folder, 15), Path.GetFileName(folder.TrimEnd('\\', '/')), DetailsModel.BranchOf(folder), () => OpenFolder(folder), "fd.envcard.repository").Tip(folder);
            Context(row, () => [new("remove", Texts.Details_RemoveRepository) { Run = () => model.RemoveRepository(folder) }]);
            column.Children.Add(row);
        }
        if (all.Count > MostRepositories)
        {
            column.Children.Add(More(allRepositories, allRepositories ? Texts.Details_ShowFewer : Texts.Details_ShowMore.Fill(("n", all.Count - MostRepositories)), () => { allRepositories = !allRepositories; again(); }, "fd.envcard.repositories.more"));
        }
        return column;
    }

    // Servers, automations

    private StackPanel Servers()
    {
        var all = model.Servers;
        var column = Kit.Column(0, Head(Texts.Details_Servers));
        foreach (var s in all.Take(servers))
        {
            var row = Row(new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 6, Height = 6, Fill = Tokens.Brush("Added") }, s.name, $"localhost:{s.port}", () =>
            {
                if (Rows.CtrlHeld) { services.OpenLink(s.url); return; }
                model.OpenSurface("browser");
                services.Conversation.OpenInBrowser(s.url);
            }, "fd.envcard.server", null, Texts.Details_OpenPreview.Fill(("name", $"{s.name} localhost:{s.port}"))).Tip(Texts.Details_ServerTip);
            column.Children.Add(Beside(row, Small(AppIcon.Open, Texts.Details_OpenBrowser, () => services.OpenLink(s.url), "fd.envcard.server.open", 28)));
        }
        if (all.Count > MostServers)
        {
            var left = all.Count - servers;
            column.Children.Add(More(left <= 0, left > 0 ? Texts.Details_ShowMore.Fill(("n", Math.Min(left, MostServers))) : Texts.Details_ShowLess, () => { servers = left > 0 ? servers + MostServers : MostServers; again(); }, "fd.envcard.servers.more"));
        }
        return column;
    }

    private StackPanel Automations()
    {
        void Manage() => services.OpenSettings("scheduled-tasks");
        var column = Kit.Column(0, Head(Texts.Details_Automations, Small(AppIcon.Settings, Texts.Details_ManageTasks, Manage, "fd.envcard.automations", 22, 13, 22)));
        foreach (var t in model.Automations)
        {
            var row = Row(Kit.Icon(AppIcon.Clock, 14), t.Title, t.Enabled ? null : Texts.Details_Paused, Manage, "fd.envcard.automation", null, Texts.Details_EditOf.Fill(("name", t.Title))).Tip(Texts.Details_EditAutomation);
            column.Children.Add(Beside(row, Small(t.Enabled ? AppIcon.Pause : AppIcon.Play, (t.Enabled ? Texts.Details_Pause : Texts.Details_Resume).Fill(("title", t.Title)), () => _ = model.Project.EnableScheduleAsync(t, !t.Enabled), "fd.envcard.automation.toggle", 24, 12),
                Small(AppIcon.Command, Texts.Details_RunNow.Fill(("title", t.Title)), () => _ = model.Project.RunScheduleAsync(t), "fd.envcard.automation.run", 24, 12)));
        }
        return column;
    }

    // Lineage

    private static string Status(ThreadView t) => Rust.ThreadDetailsAgentStatus(t, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());

    private StackPanel Lineage()
    {
        var column = Kit.Column(0, Head(Texts.Details_Lineage));
        void Open(ThreadView t) => services.Conversation.OpenThread(t.id, Rows.CtrlHeld);
        if (model.Has("lineage"))
        {
            if (model.Parent is { } parent) column.Children.Add(Row(Kit.Icon(AppIcon.Up, 13), parent.title, Texts.Details_Parent, () => services.Shell.Open(parent.id), "fd.envcard.parent", null, Texts.Details_OpenParent));
            if (model.Agents is { Count: > 0 } agents)
            {
                var end = Kit.Row(8, Kit.Text(agents.Count.ToString(CultureInfo.CurrentCulture), 12, "FgMuted", FontWeights.Medium), Kit.Icon(agentsOpen ? AppIcon.Expand : AppIcon.Next, 13));
                var said = (agentsOpen ? Texts.Details_CollapseAgents : Texts.Details_ExpandAgents).Fill(("running", Rust.ThreadDetailsAgentsRunning([.. agents])));
                column.Children.Add(Row(Kit.Icon(AppIcon.Bot, 16), Texts.Agents_Title, null, () => { agentsOpen = !agentsOpen; again(); }, "fd.envcard.agents", end, said));
                if (agentsOpen) foreach (var a in agents) column.Children.Add(Agent(a, Open));
            }
        }
        if (!model.Has("sideChats") || model.SideChats is not { Count: > 0 } chats) return column;
        var running = chats.Count(c => ThreadStatuses.IsWorking(c.status));
        var title = running > 0 ? Texts.Details_SideChatsRunning.Fill(("n", running)) : Texts.Details_SideChats;
        column.Children.Add(Row(Kit.Icon(AppIcon.SideChat, 16), title, null, () => { }, "fd.envcard.sideChats", Kit.Text(chats.Count.ToString(CultureInfo.CurrentCulture), 12, "FgMuted", FontWeights.Medium)));
        foreach (var c in chats) column.Children.Add(Row(Kit.Icon(AppIcon.SideChat, 14), c.title, null, () => Open(c), "fd.envcard.sideChat", Kit.Text(Status(c), 11, "FgMuted"), Texts.Details_OpenSideChat.Fill(("title", c.title))));
        return column;
    }

    private Grid Agent(ThreadView a, Action<ThreadView> open)
    {
        var name = Rust.AgentCleanTitle(a.title, null);
        var row = Row(Kit.Icon(AppIcon.DownRight, 12), name, null, () => open(a), "fd.envcard.agent", Kit.Text(Status(a), 11, "FgMuted"), Texts.Details_OpenAgent.Fill(("title", name)));
        AutomationProperties.SetHelpText(row, Texts.Details_AgentStatus.Fill(("model", a.modelId ?? name), ("status", Status(a))));
        var stop = ThreadStatuses.IsWorking(a.status) ? Small(AppIcon.StopCircle, Texts.Details_StopAgent, () => _ = services.Threads.StopAsync(a.id), "fd.envcard.agent.stop", 24, 13) : null;
        return Beside(row, stop);
    }

    // Tasks, usage

    private StackPanel Tasks()
    {
        var steps = model.Tasks;
        var done = steps.Count(s => s.state == PlanStepState.Done);
        var counts = Texts.Details_DoneOf.Fill(("done", done), ("total", steps.Count));
        var detail = steps.Count == 0 ? null : done == steps.Count ? Texts.Details_AllDone : counts;
        var column = Kit.Column(0, Row(Kit.Icon(AppIcon.CheckList, 15), Texts.Details_Tasks, detail, () => { tasksOpen = !tasksOpen; again(); }, "fd.envcard.tasks", Kit.Icon(tasksOpen ? AppIcon.Expand : AppIcon.Next, 13),
            (tasksOpen ? Texts.Details_CollapseTasks : Texts.Details_ExpandTasks).Fill(("done", done), ("total", steps.Count))));
        if (!tasksOpen) return column;
        if (steps.Count == 0) column.Children.Add(Kit.Text(Texts.Details_NoTasks, 12, "FgMuted").Pad(36, 5, 0, 5));
        foreach (var s in allTasks ? steps : steps.Take(MostTasks))
        {
            var (symbol, ink, said) = s.state switch { PlanStepState.Done => ("checkmark.circle.fill", "Done", Texts.Details_Completed), PlanStepState.Active => ("circle.dotted", "FgMuted", Texts.Details_Running), _ => ("circle", "FgMuted", Texts.Details_Pending) };
            var line = Kit.Line(8, ("14", Rows.Symbol(symbol, 12, ink)), ("*", Kit.Text(s.title, 12, "ControlFg").Tip(s.title)), ("Auto", Kit.Text(said, 11, "FgMuted")));
            (line.Height, line.Padding) = (24, new Thickness(14, 0, 8, 0));
            column.Children.Add(line.Id("fd.envcard.task"));
        }
        if (steps.Count > MostTasks) column.Children.Add(More(allTasks, allTasks ? Texts.Details_ShowLess : Texts.Details_ShowMore.Fill(("n", Math.Min(steps.Count - MostTasks, 50))), () => { allTasks = !allTasks; again(); }, "fd.envcard.tasks.more"));
        return column;
    }

    /// <summary>A title, a value, an empty bar, as on the Mac: it opens the usage.</summary>
    private SoftButton Meter(string title, string detail)
    {
        var bar = new Border { Height = 4, CornerRadius = new CornerRadius(2), Background = Tokens.Brush("Fg", 0.08) };
        var body = Kit.Column(5, Kit.Line(6, ("*", Kit.Text(title, 13, "ControlFg", FontWeights.Medium)), ("Auto", Kit.Text(detail, 12, "FgMuted"))), bar).With(c => c.Padding = new Thickness(10, 7, 10, 7));
        return SoftButton.OfRow(body, () => services.Shell.Overlays.Show(OverlayIds.Usage), 40).Tip(Texts.Details_OpenUsage).Named(Texts.Details_MeterLabel.Fill(("title", title), ("detail", detail)), "fd.envcard.usage");
    }

    /// <summary>"Machine load": measured every five seconds while it is on screen.</summary>
    private sealed partial class LoadBlock : UserControl
    {
        private readonly LoadProbe probe = new();
        private readonly StackPanel meters = Kit.Column(2);
        private int ticks;

        public LoadBlock()
        {
            IsTabStop = false;
            HorizontalContentAlignment = HorizontalAlignment.Stretch;
            Content = Kit.Column(2, Head(Texts.Details_Load), meters).Pad(0, 0, 0, 4).Id("fd.envcard.load");
            probe.Read();
            // The first second only starts the count of the processors.
            Motion.Every(this, TimeSpan.FromSeconds(1), () => { if (ticks++ % 5 == 0) Draw(); });
        }

        private void Draw()
        {
            meters.Children.Clear();
            foreach (var m in Rust.MachineLoadMeters(probe.Read()))
            {
                var part = Math.Clamp(m.fill ?? 0, 0, 1);
                var bar = new Grid
                {
                    Height = 3, ColumnDefinitions = { new() { Width = new GridLength(part, GridUnitType.Star) }, new() { Width = new GridLength(1 - part, GridUnitType.Star) } },
                    Children = { new Border { CornerRadius = new CornerRadius(1.5), Background = Tokens.Brush("Fg", 0.08) }.With(b => Grid.SetColumnSpan(b, 2)), new Border { CornerRadius = new CornerRadius(1.5), Background = m.hot ? Tokens.Brush("NeedsYou") : Tokens.Brush("Fg", 0.45) } },
                };
                var head = Kit.Line(6, ("Auto", Kit.Text(m.label, 12, "ControlFg", FontWeights.Medium)), ("*", Kit.Text(m.value, 11, m.hot ? "NeedsYou" : "FgMuted", wrap: true).Digits().With(t => { t.HorizontalAlignment = HorizontalAlignment.Right; t.TextAlignment = TextAlignment.Right; })));
                var column = Kit.Column(3, head, bar, m.note is { } note ? Kit.Text(note, 11, m.hot ? "NeedsYou" : "FgMuted", wrap: true) : null);
                meters.Children.Add(column.Pad(10, 4, 10, 4));
                AutomationProperties.SetName(column, $"{m.label}, {m.value}");
            }
        }
    }
}
