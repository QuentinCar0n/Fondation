using System.Diagnostics;
using System.Text.Json;
using Fondation.App.ChatViews;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using uniffi.fondation_client_core;

namespace Fondation.App.SettingsPages;

/// <summary>Settings > Projects (ProjectsSettingsPage): the list, and all that belongs to the project that is picked.</summary>
public sealed partial class ProjectsPage : UserControl
{
    private readonly AppServices services;
    private readonly Rows rows;

    public ProjectsPage(AppServices services)
    {
        this.services = services;
        rows = new Rows(services);
        IsTabStop = false;
        var known = "";
        void Shell()
        {
            // A new name, folder or project: the page is made again. Other changes of the shell leave it alone.
            var now = string.Join('|', Projects.Select(p => $"{p.Id} {p.Name} {p.RootPath} {p.Full.defaultBranch} {p.Full.setupScript} {p.Full.autoPull} {p.Full.defaultProviderInstanceId}"));
            if (now == known) return;
            known = now;
            Content = rows.Scoped(Make);
        }
        void Told(CoreEvent e) { if (e is CoreEvent.ShellChanged) services.Post(Shell); }
        this.While(() => services.Core.Event += Told, () => services.Core.Event -= Told);
        Shell();
        Content ??= rows.Scoped(Make);
    }

    private IReadOnlyList<ProjectInfo> Projects => [.. (services.Core.Shell?.Projects ?? []).Where(p => p.Id != ProjectInfo.NoProjectId && !ProjectInfo.IsBotProject(p.Id))];

    private FrameworkElement Make()
    {
        var project = Projects.FirstOrDefault(p => p.Id == services.Scope.Project);
        var model = project is null ? null : new ProjectSettings(services, project);
        var column = Kit.Column(0,
            rows.Advanced
                ? new SettingsSection(Texts.ProjectSet_Import, gap: 28) { new SettingsRow(Texts.ProjectSet_ImportRow, services.Core.Shell?.EnvironmentName ?? "", SoftButton.Action(Texts.ProjectSet_Open, () => _ = AddAsync()).Id("fd.settings.project.add")) }
                : new SettingsSection(Texts.ProjectSet_Title, gap: 28) { new SettingsRow(Texts.ProjectSet_Add, Texts.ProjectSet_AddDetail, SoftButton.Action(Texts.ProjectSet_ChooseFolder, () => _ = AddAsync()).Id("fd.settings.project.add")) },
            rows.ScopeBar("projects"));
        if (model is not null) foreach (var part in One(model)) if (part is not null) column.Children.Add(part);
        if (rows.Advanced) column.Children.Add(new ActionsSection(services, model));
        column.Children.Add(Kit.Text(Projects.Count == 0 ? rows.Advanced ? Texts.ProjectSet_NoneAdvanced : Texts.ProjectSet_None : rows.Advanced ? Texts.ProjectSet_ChooseAdvanced : Texts.ProjectSet_Choose, 14, "SettingsMuted", wrap: true).Pad(12, 0, 12, 12));
        if (Projects.Count > 0) column.Children.Add(List());
        if (rows.Advanced)
        {
            // Xcode has no version for Windows; Visual Studio takes its place.
            column.Children.Add(new SettingsSection(Texts.ProjectSet_Editor)
            {
                rows.Pick(rows.Daemon("preferred_editor", "cursor"), Texts.ProjectSet_Favorite, Texts.ProjectSet_FavoriteDetail,
                    [new("cursor", "Cursor"), new("code", "VS Code"), new("zed", "Zed"), new("devenv", "Visual Studio"), new("subl", "Sublime Text"), new("idea", "IntelliJ IDEA")]),
            });
        }
        return column;
    }

    private async Task AddAsync()
    {
        if (await services.PickFolderAsync() is not { } path) return;
        await services.Threads.CreateProjectAsync(Path.GetFileName(path.TrimEnd('\\')) is { Length: > 0 } name ? name : path, path);
        await services.Core.RefreshAsync();
    }

    private SettingsSection List()
    {
        var section = new SettingsSection();
        foreach (var p in Projects)
        {
            var open = services.Scope.Project == p.Id;
            section.Add(SoftButton.OfRow(Kit.Line(12, ("Auto", new ProjectBadge { ProjectName = p.Name, Width = 16, Height = 16 }),
                ("*", Kit.Column(0, Kit.Text(p.Name, 14, "SettingsStrong", FontWeights.Medium), Kit.Text(p.RootPath, 12, "SettingsMuted")).With(c => c.VerticalAlignment = VerticalAlignment.Center)),
                ("Auto", Kit.Icon(open ? AppIcon.Expand : AppIcon.Next, 14, "SettingsMuted"))).With(g => g.Padding = new Thickness(12, 0, 12, 0)),
                () => services.Scope.Set(open ? "" : p.Id), 60, 0).Named(p.Name, "fd.settings.project." + p.Id).State(open ? Texts.Setting_Expanded : Texts.Setting_Collapsed));
        }
        return section;
    }

    private IEnumerable<FrameworkElement?> One(ProjectSettings model)
    {
        var p = model.Project;
        if (rows.Advanced) yield return Kit.Text(Texts.ProjectSet_Hint, 12, "SettingsMuted", wrap: true).Pad(12, 0, 12, 16);

        var pin = new Source<bool>(() => services.PinnedProjects.Contains(p.Id), _ => services.TogglePinnedProject(p.Id), (e, act) => rows.OnPref(e, k => k == "fondation.sidebar.pinnedProjects", act));
        var section = new SettingsSection(Texts.ProjectSet_One)
        {
            new SettingsRow(Texts.ProjectSet_Name, Texts.ProjectSet_NameDetail, NameField(model)),
        };
        if (rows.Advanced) section.Add(new ProjectIconRow(services, p));
        section.Add(rows.Switch(pin, Texts.ProjectSet_Pin, Texts.ProjectSet_PinDetail, Texts.ProjectSet_PinLabel));
        if (rows.Advanced)
        {
            section.Add(Archive(p));
            section.Add(SettingsStackRow.Advanced(
                new SettingsRow(Texts.ProjectSet_Branch, "", Fields.Text(p.Full.defaultBranch ?? "", "main", 240, mono: true, label: Texts.ProjectSet_Branch).Commit(v => _ = model.ChangeAsync("default_branch", v.Trim()))),
                new SettingsRow(Texts.ProjectSet_Pull, Texts.ProjectSet_PullDetail, Fields.Switch(p.Full.autoPull, v => _ = model.ChangeAsync("auto_pull", v), Texts.ProjectSet_Pull)),
                new SettingsRow(Texts.ProjectSet_Setup, Texts.ProjectSet_SetupDetail, Fields.Text(p.Full.setupScript ?? "", "npm install", 240, mono: true, label: Texts.ProjectSet_Setup).Commit(v => _ = model.ChangeAsync("setup_script", v)))));
        }
        yield return section;

        if (rows.Advanced)
        {
            yield return NewThreads(model);
            yield return new RepositoriesSection(services, model);
            yield return Checkouts(p);
            yield return new WorktreeLayoutSection(services, p);
        }

        SoftButton Remove(string title, string id) => SoftButton.Action(title, destructive: true).Confirm(Texts.ProjectSet_RemoveTitle.Fill(("name", p.Name)), Texts.ProjectSet_RemoveMessage, () =>
        {
            services.Scope.Set("");
            _ = model.RemoveAsync();
        }, Texts.ProjectSet_Remove, true).Id(id);
        var danger = new SettingsSection(Texts.ProjectSet_Danger);
        if (rows.Advanced) danger.Add(new SettingsRow(Texts.ProjectSet_RemoveCheckout, Texts.ProjectSet_RemoveCheckoutDetail, Remove(Texts.ProjectSet_RemoveCheckout, "fd.settings.project.removeCheckout")));
        danger.Add(new SettingsRow(Texts.ProjectSet_RemoveProject, Texts.ProjectSet_RemoveProjectDetail, Remove(Texts.ProjectSet_RemoveProject, "fd.settings.project.remove")));
        yield return danger;
    }

    private static TextBox NameField(ProjectSettings model)
    {
        var box = Fields.Text(model.Project.Name, model.Project.Name, 240, label: Texts.ProjectSet_NameLabel).Id("fd.settings.project.name");
        return box.Commit(v => { if (v.Trim().Length == 0) box.Text = model.Project.Name; _ = model.RenameAsync(v); });
    }

    private FrameworkElement Archive(ProjectInfo p)
    {
        var archived = rows.Bool("pref.project.archived." + p.Id);
        return Rows.Live(archived, (on, set) => new SettingsRow(Texts.ProjectSet_Archive, on ? Texts.ProjectSet_ArchivedDetail : Texts.ProjectSet_ArchiveDetail,
            SoftButton.Action(on ? Texts.ProjectSet_Unarchive : Texts.ProjectSet_Archive, () => archived.Set(!on)).Id("fd.settings.project.archive")));
    }

    private SettingsSection NewThreads(ProjectSettings model)
    {
        var p = model.Project;
        var book = services.Providers;
        var key = "pref.project.workspace." + p.Id;
        var own = rows.Text(key);
        var workspace = own with { Get = () => own.Get() is { Length: > 0 } v ? v : services.Prefs.Text("pref.threads.defaultWorkspace") is { Length: > 0 } usual ? usual : "local" };
        List<PickerOption> providers = [.. book.List.Select(i => new PickerOption(i.instanceId, i.models.Find(m => m.id == i.defaultModel)?.label ?? i.label))];
        return new SettingsSection(Texts.ProjectSet_NewThreads)
        {
            new SettingsRow(Texts.ProjectSet_Model, Texts.ProjectSet_ModelDetail, Rows.Wide(Fields.Picker(p.Full.defaultProviderInstanceId ?? "claude-default", providers, v => _ = model.ChangeAsync("default_provider_instance_id", v), Texts.ProjectSet_ModelLabel, false), 176)),
            rows.Pick(workspace, Texts.ProjectSet_Workspace, Texts.ProjectSet_WorkspaceDetail, [new("local", Texts.Defaults_Checkout), new("worktree", Texts.Defaults_Worktree)], Texts.ProjectSet_WorkspaceLabel, width: 160),
        };
    }

    private SettingsSection Checkouts(ProjectInfo p)
    {
        var grouping = rows.Text("pref.project.grouping." + p.Id);
        var name = services.Core.Shell?.EnvironmentName ?? Texts.Daemon_ThisPc;
        return new SettingsSection(Texts.ProjectSet_Checkouts, Texts.ProjectSet_CheckoutsDetail)
        {
            new SettingsRow(name, p.RootPath, Rows.Live(grouping, (v, set) => Rows.Wide(Fields.Picker(v,
                [new("", Texts.ProjectSet_GroupDefault.Fill(("label", Texts.ProjectSet_GroupRepository))), new("repository", Texts.ProjectSet_GroupRepository), new("repository_path", Texts.ProjectSet_GroupPath), new("separate", Texts.ProjectSet_GroupSeparate)],
                set, Texts.ProjectSet_GroupLabel.Fill(("path", p.RootPath), ("name", name), ("id", services.Facts.Machine?.Id ?? "local")), false), 230))),
        };
    }
}

/// <summary>The icon of a project: chosen in the sheet, or a picture of its folder (ProjectIconRow).</summary>
public sealed partial class ProjectIconRow : UserControl
{
    public ProjectIconRow(AppServices services, ProjectInfo project)
    {
        IsTabStop = false;
        var keys = Rust.ProjectIconKeys(project.Id, project.Name);
        string Now() => keys.Select(services.Prefs.Text).FirstOrDefault(t => t.Length > 0) ?? "";
        void Set(string value) { foreach (var k in keys) if (value.Length == 0) services.Prefs.Reset(k); else services.Prefs.Set(k, value); }
        void Draw()
        {
            var now = Now();
            var detail = Rust.ProjectIconChoice(now) switch
            {
                ProjectIconChoice.Emoji => Texts.ProjectSet_IconEmoji, ProjectIconChoice.Monogram => Texts.ProjectSet_IconMonogram, ProjectIconChoice.File f => Path.GetFileName(f.path),
                null => Texts.ProjectSet_IconAuto, _ => now.Split(':', '/')[1],
            };
            var file = SoftButton.Action(Texts.ProjectSet_IconFile, height: 24).Named(Texts.ProjectSet_IconFileLabel, "fd.settings.project.iconFile");
            file.Click += (_, _) => PickFile(file, services, project, Set);
            Content = new SettingsRow(Texts.ProjectSet_Icon, detail, Kit.Row(8, new ProjectBadge { ProjectName = project.Name, Width = 24, Height = 24 },
                SoftButton.Action(Texts.ProjectSet_IconChoose, () => services.Shell.Overlays.Show("chats.projectIcon", new ProjectIconRequest(project.Id, project.Name)), height: 24).Named(Texts.ProjectSet_IconChooseLabel, "fd.settings.project.icon"), file),
                extra: now.Length == 0 ? null : SoftButton.OfIcon(AppIcon.Reset, Texts.ProjectSet_IconReset, () => Set(""), 20, 12, "SettingsMuted"));
        }
        new Rows(services).OnPref(this, k => keys.Contains(k), Draw);
        Draw();
    }

    private static void PickFile(FrameworkElement at, AppServices services, ProjectInfo project, Action<string> set)
    {
        var flyout = new Flyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedRight };
        var list = new StackPanel();
        IReadOnlyList<string>? all = null;
        var search = Fields.Text("", Texts.ProjectSet_ImageSearch, double.NaN);
        async Task Choose(string path)
        {
            flyout.Hide();
            // A picture Windows cannot read would leave the project without an icon.
            if (!path.EndsWith(".svg", StringComparison.OrdinalIgnoreCase) && !await Readable(path))
            {
                services.Toasts.Show(ToastKind.Error, Texts.ProjectSet_ImageFailed, Texts.ProjectSet_ImageBad.Fill(("file", Path.GetFileName(path))));
                return;
            }
            set("file:" + path);
        }
        void Fill()
        {
            list.Children.Clear();
            var q = search.Text.Trim();
            var found = all?.Where(f => q.Length == 0 || f.Contains(q, StringComparison.CurrentCultureIgnoreCase)).Take(8).ToList();
            if (found is not { Count: > 0 }) { list.Children.Add(Kit.Text(all is null ? Texts.ProjectSet_Loading : Texts.ProjectSet_ImageNone, 12, "SettingsMuted").Pad(4, 4, 4, 4)); return; }
            foreach (var f in found) list.Children.Add(SoftButton.OfRow(Kit.Text(f, 11.5, "SettingsStrong", mono: true).Pad(4, 0, 4, 0), () => _ = Choose(Path.Combine(project.RootPath, f)), 24, 5).Tip(f).Named(f));
        }
        async Task Load() { all = await Task.Run(() => ProjectSettings.Images(project.RootPath)); Fill(); }
        search.TextChanged += (_, _) => Fill();
        Fill();
        _ = Load();
        flyout.Content = Kit.Column(8, Kit.Text(Texts.ProjectSet_ImageTitle, 13, "SettingsStrong", FontWeights.SemiBold), search, list, Kit.Row(8,
            SoftButton.Action(Texts.ProjectSet_Browse, async () => { if (await services.PickFileAsync() is { } f) await Choose(f); }, height: 24), SoftButton.Action(Texts.ProjectSet_Close, flyout.Hide, height: 24))).With(c => c.Width = 260);
        flyout.ShowAt(at);
    }

    private static async Task<bool> Readable(string path)
    {
        try
        {
            using var stream = File.OpenRead(path);
            await Windows.Graphics.Imaging.BitmapDecoder.CreateAsync(stream.AsRandomAccessStream());
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Runtime.InteropServices.COMException or ArgumentException) { return false; }
    }
}

/// <summary>The folders of a project (ProjectRepositoriesSection).</summary>
public sealed partial class RepositoriesSection : UserControl
{
    private readonly AppServices services;
    private readonly ProjectSettings model;

    public RepositoriesSection(AppServices services, ProjectSettings model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = false;
        Draw();
    }

    private void Draw()
    {
        var p = model.Project;
        var section = new SettingsSection(Texts.ProjectSet_Repositories, Texts.ProjectSet_RepositoriesDetail, accessory: SoftButton.Action(Texts.ProjectSet_AddFolder, Add, height: 24, icon: AppIcon.Add).Id("fd.settings.project.addFolder"))
        {
            new SettingsRow(services.Core.Shell?.EnvironmentName ?? Texts.Daemon_ThisPc, p.RootPath, SoftButton.Action(Texts.ProjectSet_Reveal, () => Reveal(p.RootPath), height: 24)),
        };
        foreach (var f in model.Folders) section.Add(new SettingsRow(Path.GetFileName(f) is { Length: > 0 } n ? n : f, f, SoftButton.Action(Texts.ProjectSet_Remove, () => { model.RemoveFolder(f); Draw(); }, height: 24)));
        foreach (var f in model.Suggested())
        {
            var name = Path.GetFileName(f) is { Length: > 0 } n ? n : f;
            section.Add(new SettingsRow(name, f, SoftButton.OfIcon(AppIcon.Add, Texts.ProjectSet_AddToProject.Fill(("name", name)), () => { model.AddFolder(f); Draw(); }, rest: "SettingsMuted"), badge: Texts.ProjectSet_InWorkspace));
        }
        Content = section;
    }

    /// <summary>File Explorer with the folder chosen in it.</summary>
    internal static void Reveal(string path)
    {
        try { Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{path}\"") { UseShellExecute = false })?.Dispose(); }
        catch (System.ComponentModel.Win32Exception) { }
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")] internal static extern bool MessageBeep(uint kind);

    private void Add() => Sheets.Show(services, close =>
    {
        var box = Fields.Text("", @"C:\path\to\repository", 360, mono: true, label: Texts.ProjectSet_FolderPath).Id("fd.settings.folderPath");
        var list = new StackPanel { MinHeight = 120 };
        var round = 0;
        async Task Look()
        {
            var mine = ++round;
            var typed = box.Text;
            var found = await Task.Run(() => ProjectSettings.Browse(typed));
            if (mine != round) return;
            list.Children.Clear();
            foreach (var f in found.Take(8)) list.Children.Add(SoftButton.OfRow(Kit.Row(6, Kit.Icon(AppIcon.Folder, 13, "SettingsMuted"), Kit.Text(f, 12, "SettingsStrong", mono: true)), () => { box.Text = f + "\\"; box.Select(box.Text.Length, 0); box.Focus(FocusState.Programmatic); }, 26, 5).Named(f));
            if (found.Count > 8) list.Children.Add(Kit.Text(Texts.ProjectSet_FolderMore.Fill(("n", found.Count - 8)), 12, "SettingsMuted").Pad(0, 4, 0, 0));
        }
        box.TextChanged += (_, _) => _ = Look();
        _ = Look();
        var add = SoftButton.Action(Texts.ProjectSet_AddButton, () =>
        {
            if (model.AddFolder(box.Text)) { close(); Draw(); } else MessageBeep(0x30);
        }, prominent: true).Id("fd.settings.folder.add");
        return Sheets.Frame(500, Texts.ProjectSet_AddFolder, Texts.ProjectSet_AddFolderHelp, Kit.Column(10,
            Kit.Row(8, box, SoftButton.Action(Texts.ProjectSet_Browse, async () => { if (await services.PickFolderAsync() is { } path) box.Text = path; })), list), SoftButton.Action(Texts.Setting_Cancel, close), add);
    });
}

/// <summary>The commands with which a repository lays out its worktrees, each one approved here (ProjectWorktreeLayoutSection).</summary>
public sealed partial class WorktreeLayoutSection : UserControl
{
    private readonly AppServices services;
    private readonly string path;
    private bool forbidden, busy;

    public WorktreeLayoutSection(AppServices services, ProjectInfo project)
    {
        this.services = services;
        path = $"/api/projects/{Uri.EscapeDataString(project.Id)}/layout-commands";
        IsTabStop = false;
        _ = LoadAsync();
    }

    private async Task LoadAsync()
    {
        var answer = await services.Core.GetAsync(path);
        if (answer.Status == 404) { Content = null; return; }
        Show(answer);
    }

    private void Show(CoreAnswer answer)
    {
        if (answer.Json is not { ValueKind: JsonValueKind.Object } o || !o.TryGetProperty("commands", out var commands) || commands.ValueKind != JsonValueKind.Array)
        {
            Content = new SettingsSection(Texts.WorkLayout_Title) { new SettingsRow(Texts.WorkLayout_Failed, answer.Failure, SoftButton.Action(Texts.WorkLayout_Retry, () => _ = LoadAsync())) };
            return;
        }
        var list = commands.EnumerateArray().ToList();
        if (list.Count == 0) { Content = null; return; }
        var denial = o.TryGetProperty("policy_denial", out var d) && d.ValueKind == JsonValueKind.String ? d.GetString() : null;
        var section = new SettingsSection(Texts.WorkLayout_Title) { Kit.Text(denial ?? Texts.WorkLayout_Note, 12, "SettingsMuted", wrap: true).Pad(12, 10, 12, 10) };
        foreach (var c in list)
        {
            string kind = c.GetProperty("kind").GetString() ?? "", command = c.GetProperty("command").GetString() ?? "";
            var approved = c.TryGetProperty("approved", out var a) && a.ValueKind == JsonValueKind.True;
            var (word, tint) = denial is not null ? (Texts.WorkLayout_Off, "SettingsMuted") : approved ? (Texts.WorkLayout_Approved, "Done") : (Texts.WorkLayout_Needs, "Amber");
            var create = kind == "create";
            var button = SoftButton.Action(approved ? Texts.WorkLayout_Revoke : Texts.WorkLayout_Approve, () => _ = SetAsync(kind, approved ? null : command), prominent: !approved, height: 24)
                .Named((approved ? Texts.WorkLayout_RevokeLabel : Texts.WorkLayout_ApproveLabel).Fill(("kind", kind)), "fd.settings.layout." + kind);
            button.IsEnabled = !busy && !forbidden && (approved || denial is null);
            section.Add(Kit.Column(8, Kit.Line(8, ("*", Kit.Row(8, Kit.Text(create ? Texts.WorkLayout_Create : Texts.WorkLayout_Remove, 14, "SettingsStrong"),
                Kit.Box(Kit.Text(word, 11, tint, FontWeights.Medium), "SettingsFill", radius: 9, padding: new Thickness(7, 1, 7, 1)))), ("Auto", button)),
                Kit.Text(create ? Texts.WorkLayout_CreateDetail : Texts.WorkLayout_RemoveDetail, 12, "SettingsMuted", wrap: true),
                Kit.Box(Kit.Text(command, 11.5, "SettingsStrong", wrap: true, mono: true).With(t => t.IsTextSelectionEnabled = true), "SettingsFill", radius: 6, padding: new Thickness(8, 6, 8, 6))).Pad(12, 10, 12, 10));
        }
        if (forbidden) section.Add(Kit.Text(Texts.WorkLayout_Forbidden, 12, "SettingsMuted", wrap: true).Pad(12, 8, 12, 8));
        Content = section;
    }

    /// <summary>The text that is shown goes with the approval: a file that changed meanwhile is refused.</summary>
    private async Task SetAsync(string kind, string? command)
    {
        if (busy) return;
        busy = true;
        var answer = await services.Core.PostAsync(path + "/approve", new { approvals = new[] { new { kind, command } } });
        busy = false;
        if (answer.Ok) { Show(answer); return; }
        forbidden |= answer.Status == 403;
        services.Toasts.Show(ToastKind.Error, command is null ? Texts.WorkLayout_RevokeFailed : Texts.WorkLayout_ApproveFailed, answer.Body.Length > 0 ? answer.Body : answer.Failure);
        await LoadAsync();
    }
}

/// <summary>The commands of a project for the top bar and the keys.</summary>
public sealed partial class ActionsSection : UserControl
{
    public ActionsSection(AppServices services, ProjectSettings? model)
    {
        IsTabStop = false;
        void Save(IEnumerable<ProjectAction> next) => _ = model!.SaveActionsAsync([.. next]);
        void Draw()
        {
            var actions = model?.Actions ?? [];
            var section = new SettingsSection(Texts.ProjectSet_Actions, Texts.ProjectSet_ActionsDetail);
            if (model?.ReadOnly == true) section.Add(Kit.Text(Texts.ProjectSet_ActionsReadOnly, 12, "SettingsMuted").Pad(12, 8, 12, 8));
            var importable = model?.Importable() ?? [];
            SoftButton? import = null;
            if (importable.Count > 0)
            {
                import = SoftButton.Action(Texts.ProjectSet_ImportScripts, height: 24, trailing: AppIcon.Expand).Id("fd.settings.actions.import");
                import.Click += (_, _) =>
                {
                    var menu = new MenuFlyout();
                    menu.Items.Add(new MenuFlyoutItem { Text = Texts.ProjectSet_ImportFrom, IsEnabled = false });
                    menu.Items.Add(new MenuFlyoutItem { Text = Texts.ProjectSet_ImportHelp, IsEnabled = false });
                    foreach (var a in importable)
                    {
                        var i = new MenuFlyoutItem { Text = $"{a.Name}  {a.Command}" };
                        i.Click += (_, _) => Save(model!.Actions.Append(a));
                        menu.Items.Add(i);
                    }
                    menu.ShowAt(import);
                };
            }
            section.Add(new SettingsRow(Texts.ProjectSet_Actions, Texts.ProjectSet_ActionsRow, Kit.Row(8, import,
                SoftButton.Action(Texts.ProjectSet_AddAction, () => Save(model!.Actions.Append(new(Texts.ProjectSet_NewAction, ""))), height: 24, icon: AppIcon.Add).With(b => b.IsEnabled = model is not null).Id("fd.settings.actions.add"))));
            if (actions.Count == 0) section.Add(Kit.Text(Texts.ProjectSet_NoActions, 14, "SettingsMuted").Pad(12, 8, 12, 9));
            foreach (var a in actions)
            {
                void Set(Func<ProjectAction, ProjectAction> change) => Save(model!.Actions.Select(x => x.Id == a.Id ? change(x) : x));
                Border Badge(string text) => Kit.Box(Kit.Text(text, 10.5, "SettingsMuted"), null, "SettingsFieldBorder", 4, new Thickness(5, 0, 5, 0));
                var line = Kit.Line(8, ("140", Fields.Text(a.Name, Texts.ProjectSet_Name, 140).Commit(v => Set(x => x with { Name = v }))),
                    ("Auto", a.RunOnSettle == true ? Badge(Texts.ProjectSet_OnSettle) : null), ("Auto", a.PreviewUrl is { Length: > 0 } url ? Badge(Texts.ProjectSet_Preview).Tip(url) : null),
                    ("*", Fields.Text(a.Command, Texts.ProjectSet_Command, double.NaN, mono: true).Commit(v => Set(x => x with { Command = v }))),
                    ("90", Fields.Text(a.Shortcut, Texts.ProjectSet_Shortcut, 90, mono: true).Commit(v => Set(x => x with { Shortcut = v }))),
                    ("Auto", SoftButton.Action(Texts.ProjectSet_Run, () => _ = model!.RunAsync(a), icon: AppIcon.Play).With(b => b.IsEnabled = a.Command.Length > 0)),
                    ("Auto", SoftButton.OfIcon(AppIcon.Delete, Texts.ProjectSet_DeleteAction, rest: "ToneDanger").Confirm(Texts.ProjectSet_DeleteTitle.Fill(("name", a.Name)), Texts.ProjectSet_DeleteMessage, () => Save(model!.Actions.Where(x => x.Id != a.Id)), Texts.ProjectSet_DeleteAction, true)));
                section.Add(Kit.Column(4, line, a.Command.Trim().Length == 0 && a.Name != Texts.ProjectSet_NewAction ? Kit.Text(Texts.ProjectSet_CommandNeeded, 12, "ErrorText") : null).Pad(12, 10, 12, 10));
            }
            Content = section;
        }
        if (model is not null)
        {
            model.ActionsChanged += Draw;
            _ = model.LoadActionsAsync();
        }
        Draw();
    }
}
