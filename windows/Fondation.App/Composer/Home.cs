using System.Text.Json;
using Fondation.App.ChatViews;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using uniffi.fondation_client_core;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.Composer;

/// <summary>
/// The page of a new chat: the question, the composer in the middle, and where the work happens under it
/// (MacHomeGreetingView, MacHomeFooter). Without any project it asks for one (NoProjectsHero).
/// </summary>
public sealed partial class HomePage : UserControl
{
    private readonly AppServices services;
    private readonly ComposerViewModel composer;
    private readonly ContentPresenter greeting = new() { HorizontalAlignment = HorizontalAlignment.Center }, foot = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private readonly Grid work, empty;
    private string branch = "main", drawn = "";
    private List<string> branches = [];

    public HomePage(AppServices services, ComposerViewModel composer)
    {
        (this.services, this.composer) = (services, composer);
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Stretch;
        this.Id("fd.newChat");
        var column = Kit.Column(0, greeting, new ComposerView(services, composer, true), foot).With(c => { c.VerticalAlignment = VerticalAlignment.Center; c.Margin = new Thickness(0, 0, 0, 100); });
        work = new Grid { Children = { column } };
        empty = new NoProjects(services).Wrapped();
        Content = new Grid { Children = { work, empty } };
        void Shell(object? _, System.ComponentModel.PropertyChangedEventArgs e) { if (e.PropertyName is nameof(ShellViewModel.DraftProject) or nameof(ShellViewModel.Projects) or nameof(ShellViewModel.HasThread)) Draw(); }
        void Property(object? _, System.ComponentModel.PropertyChangedEventArgs e) { if (e.PropertyName is nameof(ComposerViewModel.Triage) or nameof(ComposerViewModel.UseWorktree) or nameof(ComposerViewModel.Picked)) Draw(); }
        IDisposable? key = null;
        this.While(() =>
        {
            key = services.Commands.Handle("composer.branch", () => branchButton is { } b && !services.Shell.HasThread && ShowBranches(b));
            composer.StateChanged += Draw;
            composer.PropertyChanged += Property;
            services.Shell.PropertyChanged += Shell;
            Draw();
        }, () =>
        {
            key?.Dispose();
            composer.StateChanged -= Draw;
            composer.PropertyChanged -= Property;
            services.Shell.PropertyChanged -= Shell;
        });
    }

    private void Draw()
    {
        var shell = services.Shell;
        var project = shell.DraftProject;
        var none = shell.Projects.Count == 0 && project is null && services.Core.Shell is not null && !composer.Triage;
        work.Shown(!none);
        empty.Shown(none);
        var state = $"{project?.Id}|{project?.Name}|{composer.Triage}|{composer.UseWorktree}|{composer.Picked}|{composer.PreviousWorktree}|{composer.RepositoryChoice.label}|{composer.Repositories.Count}|{composer.Advanced}|{branch}";
        if (state == drawn) return;
        var other = !drawn.StartsWith(project?.Id + "|", StringComparison.Ordinal);
        drawn = state;
        greeting.Content = composer.Triage ? new TriageHero(services) : Greeting(project);
        foot.Content = Foot(project);
        // Last: without a connection it answers at once, and draws again.
        if (other) _ = LoadBranches();
    }

    private StackPanel Greeting(ProjectInfo? project)
    {
        TextBlock Words(string text) => Kit.Text(text, 30, "Fg").With(t => { t.CharacterSpacing = -25; t.TextTrimming = TextTrimming.None; });
        var without = project?.Id == ProjectInfo.NoProjectId;
        // A space at the end of a text has no width here: it is a margin.
        var title = Kit.Row(0, Words(without ? Texts.Home_WorkOn : project is null ? Texts.Home_Build : Texts.Home_BuildIn).Pad(0, 0, without || project is null ? 0 : 7, 0));
        if (!without && project is not null) title.Children.Add(ProjectButton(project));
        title.Children.Add(Words("?"));
        title.HorizontalAlignment = HorizontalAlignment.Center;
        title.Named(without ? Texts.Home_WorkOn : $"{Texts.Home_Build} {project?.Name}", "fd.home.title").Heading(1);
        var key = services.Keys.Hint("chat.newWithoutProject");
        SoftButton? under = null;
        if (without)
        {
            under = new SoftButton { MinHeight = 24, Padding = new Thickness(4, 0, 4, 0), Content = Kit.Row(4, Kit.Text(Texts.Chats_NoProject, 14, "FgMuted", FontWeights.Medium), Kit.Icon(AppIcon.Expand, 9).With(i => i.Opacity = 0.6)) }.Colors(null, "Fg04").Tip(Texts.Home_ChooseProject).Named(Texts.Chats_NoProject, "fd.home.noProject");
            under.Click += (_, _) => PickProject(under);
        }
        else if (project is not null)
        {
            under = new SoftButton { MinHeight = 24, Padding = new Thickness(4, 0, 4, 0), Content = Kit.Text(Texts.Home_Without, 14, "FgMuted", FontWeights.Medium) }.Colors(null, "Fg04").Does(() => services.Commands.Run("chat.newWithoutProject")).Tip(key ?? Texts.Home_WithoutTip).Named(Texts.Home_Without, "fd.home.without");
        }
        if (under is not null) under.HorizontalAlignment = HorizontalAlignment.Center;
        return Kit.Column(8, title, under).Pad(0, 0, 0, 16);
    }

    private SoftButton ProjectButton(ProjectInfo project)
    {
        var name = Kit.Text(project.Name, 30, "Fg", FontWeights.Medium).With(t => { t.CharacterSpacing = -25; t.MaxWidth = 340; });
        var line = new Border { Height = 1.5, Background = Tokens.Brush("Fg"), Opacity = 0.3, VerticalAlignment = VerticalAlignment.Bottom, Margin = new Thickness(0, 0, 0, 2) };
        var b = new SoftButton { Padding = new Thickness(0), MinHeight = 0, Content = new Grid { Children = { name, line } } }.Colors(null, "Fg04").Tip(Texts.Home_ChooseProject).Named(Texts.Home_ProjectLabel.Fill(("name", project.Name)), "fd.home.project");
        b.HoverFill = Tokens.Clear;
        b.PointerEntered += (_, _) => line.Opacity = 0.7;
        b.PointerExited += (_, _) => line.Opacity = 0.3;
        b.Click += (_, _) => PickProject(b);
        return b;
    }

    private void PickProject(FrameworkElement at)
    {
        var flyout = new Flyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft, FlyoutPresenterStyle = Popups.Bare() };
        flyout.Content = new ProjectPicker(services, flyout.Hide);
        flyout.ShowAt(at);
    }

    // Under the composer

    private Grid? Foot(ProjectInfo? project)
    {
        branchButton = null;
        if (project is null || project.Id == ProjectInfo.NoProjectId || composer.Triage) return null;
        SoftButton? workspace = null, repositories = null;
        if (composer.Advanced)
        {
            var words = composer.Picked?.Label ?? (composer.UseWorktree ? Texts.Workspace_New : Texts.Workspace_Current);
            workspace = FooterLabel.Button(composer.UseWorktree ? AppIcon.Branch : AppIcon.Folder, words, Texts.Workspace_Label.Fill(("title", words)), "fd.home.workspace");
            workspace.Click += (_, _) => Workspace(workspace);
            if (composer.UseWorktree && composer.Repositories.Count > 1)
            {
                var choice = composer.RepositoryChoice;
                repositories = FooterLabel.Button(AppIcon.Storage, choice.label, Texts.Repositories_Label.Fill(("label", choice.label)), "fd.home.repositories", choice.needsChoice ? "Amber" : "FgMuted");
                repositories.Click += (_, _) => { var f = new Flyout { Placement = FlyoutPlacementMode.TopEdgeAlignedLeft, FlyoutPresenterStyle = Popups.Bare(), Content = new RepositoriesPanel(composer) }; f.ShowAt(repositories); };
            }
        }
        var git = FooterLabel.Button(AppIcon.Branch, branch, Texts.Branch_Label.Fill(("branch", branch)), "fd.home.branch");
        branchButton = git;
        git.Click += (_, _) => ShowBranches(git);
        return Kit.Line(4, ("Auto", workspace), ("Auto", repositories), ("*", new Border()), ("Auto", git)).With(g => { g.MinHeight = 32; g.Padding = new Thickness(8, 8, 8, 0); });
    }

    private SoftButton? branchButton;

    private bool ShowBranches(SoftButton git)
    {
        var flyout = new Flyout { Placement = FlyoutPlacementMode.TopEdgeAlignedRight, FlyoutPresenterStyle = Popups.Bare() };
        flyout.Content = new BranchList(branches, branch, b => { flyout.Hide(); _ = Switch("switch", b, Texts.Branch_SwitchFailed); }, b => { flyout.Hide(); _ = Switch("branch", b, Texts.Branch_CreateFailed); });
        flyout.ShowAt(git);
        return true;
    }

    private void Workspace(FrameworkElement at)
    {
        var flyout = new Flyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft, FlyoutPresenterStyle = Popups.Bare() };
        SoftButton Row(AppIcon icon, string title, bool on, Action choose, string id, string tip = "") =>
            SoftButton.OfRow(Kit.Line(8, ("Auto", Kit.Icon(icon, 12, "Fg")), ("*", Kit.Text(title, 14, "Fg")), ("Auto", on ? Kit.Icon(AppIcon.Check, 12, "Fg") : null)).With(g => g.Padding = new Thickness(8, 0, 8, 0)), () => { choose(); flyout.Hide(); }, 29, 4).Tip(tip).Named(title, id).State(on ? "selected" : "");
        var previous = composer.PreviousWorktree;
        flyout.Content = Kit.Column(0, new Border { Height = 28, Padding = new Thickness(8, 6, 8, 0), Child = Kit.Text(Texts.Workspace_Title, 12, "FgMuted", FontWeights.Medium) },
            Row(AppIcon.Folder, Texts.Workspace_Current, !composer.UseWorktree && composer.Picked is null, () => composer.SetWorktree(false), "fd.workspace.current"),
            Row(AppIcon.Branch, Texts.Workspace_New, composer.UseWorktree, () => composer.SetWorktree(true), "fd.workspace.new"),
            previous is null ? null : Row(AppIcon.Reset, previous.Branch.Length > 0 ? Texts.Workspace_Previous.Fill(("branch", previous.Branch)) : Texts.Workspace_PreviousPlain, composer.Picked is not null, composer.PickPrevious, "fd.workspace.previous", previous.Label))
            .With(c => { c.MinWidth = 240; c.Padding = new Thickness(4); });
        flyout.ShowAt(at);
    }

    private async Task LoadBranches()
    {
        (branch, branches) = ("main", []);
        if (services.Shell.DraftProject is not { Id: not ProjectInfo.NoProjectId } p) return;
        var status = (await services.Core.GetAsync($"/api/projects/{p.Id}/git/status")).Json;
        var refs = (await services.Core.GetAsync($"/api/projects/{p.Id}/git/refs")).Json;
        if (services.Shell.DraftProject?.Id != p.Id) return;
        if (status is { ValueKind: JsonValueKind.Object } s && s.TryGetProperty("branch", out var b) && b.GetString() is { Length: > 0 } now) branch = now;
        if (refs is { ValueKind: JsonValueKind.Array } list)
        {
            branches = [.. list.EnumerateArray().Where(r => !(r.TryGetProperty("is_remote", out var remote) && remote.ValueKind == JsonValueKind.True)).Select(r => r.TryGetProperty("name", out var n) ? n.GetString() ?? "" : "").Where(n => n.Length > 0)];
        }
        Draw();
    }

    private async Task Switch(string verb, string name, string failure)
    {
        if (services.Shell.DraftProject is not { } p) return;
        var answer = await services.Core.PostAsync($"/api/projects/{p.Id}/git/{verb}", new { name });
        if (!answer.Ok) services.Toasts.Show(ToastKind.Error, failure, answer.Failure);
        await LoadBranches();
    }
}

/// <summary>"What went wrong?": the draft that looks into Fondation itself (TriageDraftHero).</summary>
internal sealed partial class TriageHero : UserControl
{
    public TriageHero(AppServices services)
    {
        IsTabStop = false;
        var command = Kit.Text(Texts.Triage_Command, 12, "FgMuted", mono: true);
        var copy = new SoftButton { MinHeight = 24, Padding = new Thickness(4, 0, 4, 0), Content = Kit.Row(6, Kit.Text(Texts.Triage_OrRun, 14, "FgMuted"), command) }.Colors(null, "Fg04").Tip(Texts.Triage_Copy).Named(Texts.Triage_Copy, "fd.triage.copy");
        copy.Click += async (_, _) =>
        {
            if (!services.Copy(Texts.Triage_Command, "")) return;
            command.Text = Texts.Error_Copied;
            await Task.Delay(1500);
            command.Text = Texts.Triage_Command;
        };
        Content = Kit.Column(8, Kit.Text(Texts.Triage_Title, 30, "Fg").With(t => { t.CharacterSpacing = -25; t.HorizontalAlignment = HorizontalAlignment.Center; }).Heading(1),
            Kit.Row(6, Kit.Text(Environment.MachineName.Length > 0 ? Environment.MachineName : Texts.Chats_ThisMachine, 14, "Fg", FontWeights.Medium).Tip(Texts.Triage_Detail), Kit.Text("·", 14, "FgMuted"), copy).With(r => r.HorizontalAlignment = HorizontalAlignment.Center)).Pad(0, 0, 0, 16);
    }
}

/// <summary>Which project the new chat is for (ProjectPickerPanel of ShellNoProject.swift).</summary>
internal sealed partial class ProjectPicker : UserControl
{
    private sealed record Line(string Id, string Title, string Detail, string Key, string Label, Func<UIElement> Icon, Action Run);

    private readonly AppServices services;
    private readonly Action close;
    private readonly StackPanel rows = new() { Padding = new Thickness(8) };
    private readonly TextBox search;
    private readonly List<SoftButton> buttons = [];
    private List<Line> lines = [];
    private int at;

    public ProjectPicker(AppServices services, Action close)
    {
        (this.services, this.close) = (services, close);
        IsTabStop = false;
        Width = 520;
        search = PaletteFrame.Field(Texts.Projects_Search, Texts.Projects_SearchLabel, "fd.projectPicker.search");
        search.TextChanged += (_, _) => { at = 0; Draw(); };
        var foot = PaletteFrame.Keys((PaletteFrame.Arrows, Texts.AddProject_Navigate), ([Texts.Palette_Enter], Texts.AddProject_Select), ([Texts.Palette_Esc], Texts.AddProject_Close));
        foot.VerticalAlignment = VerticalAlignment.Center;
        Content = Kit.Stack(0, ("36", Kit.Line(8, ("Auto", Kit.Icon(AppIcon.Search)), ("*", search)).Pad(12, 2, 12, 0)), ("Auto", new ScrollViewer { Content = rows, MaxHeight = 360, HorizontalScrollMode = ScrollMode.Disabled }),
            ("41", new Border { Background = Tokens.Brush("PaletteFooter"), BorderBrush = Tokens.Brush("PaletteFooterBorder"), BorderThickness = new Thickness(0, 1, 0, 0), Padding = new Thickness(16, 0, 16, 0), Child = foot }));
        PreviewKeyDown += (_, e) =>
        {
            e.Handled = true;
            if (RowSurface.Down(VirtualKey.Control) && e.Key is >= VirtualKey.Number1 and <= VirtualKey.Number9 && lines.Find(l => l.Key.EndsWith("+" + (char)e.Key, StringComparison.Ordinal)) is { } line) line.Run();
            else if (e.Key == VirtualKey.Down) Move(1);
            else if (e.Key == VirtualKey.Up) Move(-1);
            else if (e.Key == VirtualKey.Enter && at < lines.Count) lines[at].Run();
            else e.Handled = false;
        };
        Loaded += (_, _) => search.Focus(FocusState.Programmatic);
        Draw();
    }

    private void Move(int by)
    {
        if (lines.Count == 0) return;
        at = (at + by + lines.Count) % lines.Count;
        Mark();
        buttons[at].StartBringIntoView();
    }

    private void Mark()
    {
        for (var i = 0; i < buttons.Count; i++) buttons[i].Colors(i == at ? "RowHighlight" : null, "RowHighlight").State(i == at ? "selected" : "");
    }

    private void Draw()
    {
        var current = services.Shell.DraftProject?.Id;
        var words = search.Text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        bool Matches(string text) => words.All(w => text.Contains(w, StringComparison.CurrentCultureIgnoreCase));
        void Pick(string id) { close(); if (id != current) services.Shell.StartDraft(id); }
        var projects = services.Shell.Projects;
        List<Line> all = [];
        for (var i = 0; i < projects.Count; i++)
        {
            var p = projects[i];
            var now = p.Id == current;
            if (Matches($"{p.Name} {p.RootPath}")) all.Add(new(p.Id, p.Name, (now ? Texts.Picker_CurrentLocal : Texts.Picker_Local).Fill(("path", p.RootPath)), i < 9 ? $"Ctrl+{i + 1}" : "", now ? Texts.Picker_CurrentLabel.Fill(("name", p.Name)) : p.Name, () => new ProjectBadge { ProjectName = p.Name, Size = 16 }, () => Pick(p.Id)));
        }
        lines = [.. all.Where(l => l.Id == current)];
        var none = current == ProjectInfo.NoProjectId;
        if (Matches("No project without none"))
        {
            lines.Add(new(ProjectInfo.NoProjectId, Texts.Chats_NoProject, none ? Texts.Picker_Current : "", services.Keys.Hint("chat.newWithoutProject") ?? "", none ? Texts.Picker_NoProjectCurrent : Texts.Chats_NoProject, () => new ProjectBadge { HasProject = false, Size = 14 },
                () => { close(); if (!none) services.Commands.Run("chat.newWithoutProject"); }));
        }
        lines.AddRange(all.Where(l => l.Id != current));
        if (Matches("Add a project new folder")) lines.Add(new("add", Texts.Picker_Add, "", "", Texts.Picker_AddLabel, () => Kit.Icon(AppIcon.Add), () => { close(); services.Commands.Run("addProject"); }));

        rows.Children.Clear();
        buttons.Clear();
        if (lines.Count == 0)
        {
            rows.Children.Add(Kit.Text(Texts.Picker_None, 14, "FgMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Center).Pad(0, 24, 0, 24));
            return;
        }
        rows.Children.Add(new Border { MinHeight = 28, Padding = new Thickness(8, 6, 8, 0), Child = Kit.Text(Texts.Projects_Title, 12, "FgMuted", FontWeights.Medium) }.Heading(2));
        for (var i = 0; i < lines.Count; i++)
        {
            var (l, index) = (lines[i], i);
            var b = SoftButton.OfRow(Kit.Line(8, ("Auto", l.Icon()), ("*", Kit.Column(1, Kit.Text(l.Title, 14, "Fg"), l.Detail.Length == 0 ? null : Kit.Text(l.Detail, 12, "FgMuted")).With(c => c.VerticalAlignment = VerticalAlignment.Center)), ("Auto", l.Key.Length == 0 ? null : Kit.Text(l.Key, 12, "FgMuted", FontWeights.Medium)))
                .With(g => g.Padding = new Thickness(8, 0, 8, 0)), l.Run, l.Detail.Length == 0 ? 32 : 46).Named(l.Label, "fd.projectPicker." + l.Id);
            b.IsTabStop = false;
            b.PointerMoved += (_, _) => { if (at != index) { at = index; Mark(); } };
            buttons.Add(b);
            rows.Children.Add(b);
        }
        at = Math.Clamp(at, 0, lines.Count - 1);
        Mark();
    }
}

/// <summary>Without any project: add one, or start without (NoProjectsHero).</summary>
internal sealed partial class NoProjects : UserControl
{
    public NoProjects(AppServices services)
    {
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Center;
        VerticalAlignment = VerticalAlignment.Center;
        SoftButton Button(AppIcon icon, UIElement? face, string title, string ink, Action run, string id) => new SoftButton
        {
            MinHeight = 36, CornerRadius = new CornerRadius(10), Padding = new Thickness(14, 0, 16, 0),
            Content = Kit.Row(8, face ?? Kit.Icon(icon, 14, ink), Kit.Text(title, 14, ink, id == "fd.empty.addProject" ? FontWeights.SemiBold : FontWeights.Medium)),
        }.Does(run).Named(title, id);
        var add = Button(AppIcon.Add, null, Texts.Chats_AddProject, "OnAccent", () => services.Commands.Run("addProject"), "fd.empty.addProject").Colors("Accent", "Fg06");
        var without = Button(AppIcon.None, new ProjectBadge { HasProject = false, Size = 14 }, Texts.Empty_Without, "Fg", () => services.Commands.Run("chat.newWithoutProject"), "fd.empty.without").Colors("Fg04", "Fg08", "Border");
        var glow = new Microsoft.UI.Xaml.Shapes.Ellipse
        {
            Width = 620, Height = 360, IsHitTestVisible = false, Margin = new Thickness(-100, -260, -100, -100),
            Fill = new Microsoft.UI.Xaml.Media.RadialGradientBrush { GradientStops = { new Microsoft.UI.Xaml.Media.GradientStop { Color = Tokens.Color("Accent"), Offset = 0 }, new Microsoft.UI.Xaml.Media.GradientStop { Color = Windows.UI.Color.FromArgb(0, 0, 0, 0), Offset = 1 } } },
            Opacity = Tokens.Dark ? 0.10 : 0.07,
        };
        var column = Kit.Column(0, new Wordmark(28).With(w => w.HorizontalAlignment = HorizontalAlignment.Center).Pad(0, 0, 0, 30),
            Kit.Text(Texts.Empty_Title, 32, "Fg", FontWeights.SemiBold).With(t => { t.CharacterSpacing = -25; t.HorizontalAlignment = HorizontalAlignment.Center; }).Heading(1).Pad(0, 0, 0, 8),
            Kit.Text(Texts.Empty_Detail, 15, "FgMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Center).Pad(0, 0, 0, 28), Kit.Row(10, add, without).With(r => r.HorizontalAlignment = HorizontalAlignment.Center));
        Content = new Grid { Children = { glow, column } };
        if (!Motion.Reduced) column.Loaded += (_, _) => Motion.To(column, "Opacity", 1, TimeSpan.FromMilliseconds(350), 0);
    }

    public Grid Wrapped() => new() { Children = { this } };
}

/// <summary>Which repositories a new worktree takes, and the branch it starts from (WorktreeRepositoriesPanel).</summary>
internal sealed partial class RepositoriesPanel : UserControl
{
    public RepositoriesPanel(ComposerViewModel composer)
    {
        IsTabStop = false;
        Width = 300;
        var all = composer.Repositories;
        var rows = new StackPanel();
        var filter = Fields.Text("", Texts.Repositories_Filter, double.NaN).Id("fd.repositories.filter");
        var all1 = SoftButton.Ghost(Texts.Repositories_All, text: "Fg");
        var none = SoftButton.Ghost(Texts.Repositories_None, text: "Fg");
        void Choose(IEnumerable<string> paths) { composer.ChooseRepositories(paths); Draw(); }
        void Draw()
        {
            var selected = composer.RepositoryChoice.selected;
            var q = filter.Text.Trim();
            var shown = all.Where(r => q.Length == 0 || r.name.Contains(q, StringComparison.CurrentCultureIgnoreCase) || r.relativePath.Contains(q, StringComparison.CurrentCultureIgnoreCase)).ToList();
            rows.Children.Clear();
            foreach (var r in shown)
            {
                var path = r.relativePath == r.name || r.relativePath == "." ? "" : r.relativePath;
                var box = new CheckBox { IsChecked = selected.Contains(r.repositoryPath), MinHeight = 26, MinWidth = 0, Padding = new Thickness(6, 0, 0, 0), VerticalContentAlignment = VerticalAlignment.Center, Content = Kit.Row(6, Kit.Text(r.name, 13, "Fg"), Kit.Text(path, 11, "FgMuted").With(t => t.MaxWidth = 130)) }.Named($"{r.name} {path}".Trim(), "fd.repositories.item");
                box.Click += (_, _) => Choose(box.IsChecked == true ? selected.Append(r.repositoryPath) : selected.Where(p => p != r.repositoryPath));
                rows.Children.Add(box);
            }
            if (shown.Count == 0) rows.Children.Add(Kit.Text(Texts.Repositories_NoMatch, 12, "FgMuted").Pad(4, 6, 4, 6));
            all1.IsEnabled = selected.Count < all.Count;
            none.IsEnabled = selected.Count > 0;
        }
        filter.TextChanged += (_, _) => Draw();
        all1.Does(() => Choose(all.Select(r => r.repositoryPath)));
        none.Does(() => Choose([]));
        var needs = composer.RepositoryChoice.needsChoice;
        var branch = Fields.Text(composer.BaseBranch, Texts.Repositories_BasePlaceholder, double.NaN, label: Texts.Repositories_Base).Commit(v => composer.BaseBranch = v, true).Id("fd.repositories.base");
        TextBlock Label(string words) => Kit.Text(words, 12, "FgMuted", FontWeights.Medium, wrap: true);
        Content = Kit.Column(8, all.Count > 8 ? filter : null, Label(needs ? Texts.Repositories_Choose : Texts.Repositories_Each), new ScrollViewer { Content = rows, MaxHeight = 260 }, Kit.Rule("Border"), Label(Texts.Repositories_StartFrom), branch, Kit.Rule("Border"), Kit.Row(4, all1, none)).Pad(12, 12, 12, 12);
        Draw();
    }
}
