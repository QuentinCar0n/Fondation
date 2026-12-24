using Fondation.App.Controls;
using Fondation.App.Git;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using uniffi.fondation_client_core;
using Windows.System;

namespace Fondation.App.GitViews;

/// <summary>The surface Changes of the panel (DiffInspectorView): the diff of the open thread, by scope and base.</summary>
internal sealed partial class DiffPanelView : UserControl
{
    private readonly AppServices services;
    private readonly DiffPanelModel model;
    private readonly Grid toolbar = new() { Height = 40, Padding = new Thickness(12, 0, 12, 0) };
    private readonly Part bar, hooks, conflicts, tree;
    private readonly ContentControl pane = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch, IsTabStop = false };
    private readonly ColumnDefinition treeColumn = new();
    private readonly DiffList list;
    private DiffPanel panel;
    private bool? allRepositories;
    private string? pending;

    public DiffPanelView(AppServices services, DiffPanelModel model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = false;
        panel = model.Panel;
        var font = Families.Of(services.Prefs.Text("pref.appearance.monoFontFamily")) ?? Families.Mono;
        list = new DiffList(new DiffLook { Font = font, Gutter = true, Wrap = model.Wrap, Press = (_, line) => model.Write(line.key), Menu = LineMenu, Writing = () => model.Writing }, Texts.Panel_Changes, "fd.diff.list");
        bar = new Part(() => (panel.scopeTitle, panel.baseTitle, panel.targetApplies, panel.added, panel.removed, panel.allExpanded, model.Split, model.Wrap, model.IgnoreWhitespace, model.HideTests, model.ShowTree, model.Repo.Project?.Name, allRepositories), () => { Fit(); return toolbar; });
        hooks = new Part(() => model.Repo.Hooks, Hooks);
        conflicts = new Part(() => model.Conflicts, Conflicts);
        tree = new Part(() => (string.Join('|', panel.tree.Select(r => r.id + r.collapsed)), model.ShowTree, panel.anyDirOpen), Tree);
        var line = new Grid { ColumnDefinitions = { treeColumn, new ColumnDefinition() }, Children = { tree, pane } };
        Grid.SetColumn(pane, 1);
        Content = Kit.Stack(0, ("Auto", bar), ("Auto", Kit.Rule()), ("Auto", hooks), ("Auto", conflicts), ("*", line));
        this.Id("fd.diff");
        toolbar.SizeChanged += (_, _) => Fit();
        void Go(string path) { pending = path; Draw(); }
        this.While(() => { model.Changed += Draw; model.FileAsked += Go; model.Appear(); }, () => { model.Changed -= Draw; model.FileAsked -= Go; model.Disappear(); });
    }

    private void Draw()
    {
        panel = model.Panel;
        foreach (var p in new[] { bar, hooks, conflicts, tree }) p.Refresh();
        treeColumn.Width = new GridLength(model.ShowTree && panel.files.Count > 0 ? 190 : 0);
        if (panel.placeholder is not null) { pane.Content = Placeholder(); return; }
        if (!ReferenceEquals(pane.Content, list)) pane.Content = list;
        _ = ShowAsync();
    }

    // The bar: the first arrangement that fits

    private void Fit()
    {
        var project = model.Repo.Project;
        toolbar.Children.Clear();
        SoftButton Icon(AppIcon icon, string tip, Action click, string id, bool active = false) => SoftButton.OfIcon(icon, tip, click, 28, 14, active: active).State(active ? "on" : "").Id("fd.diff." + id);
        Border Bar() => new() { Width = 1, Height = 16, Margin = new Thickness(4, 0, 4, 0), Background = Tokens.Brush("FgMuted", 0.25) };
        UIElement? Repository() => project is null ? null : Menu(RepositoryTitle(true), Texts.Diff_RepositoryTip.Fill(("title", RepositoryTitle(false))), "repository", RepositoryItems, false);
        UIElement Scope() => Menu(panel.scopeTitle, Texts.Diff_ScopeLabel.Fill(("title", panel.scopeTitle)), "scope", ScopeItems, true);
        UIElement Base()
        {
            var b = Menu(panel.baseTitleShort, Texts.Diff_TargetLabel.Fill(("title", panel.baseTitle)), "base", BaseItems, false).Tip(Texts.Diff_Target);
            b.IsEnabled = panel.targetApplies;
            return Kit.Row(4, Kit.Text(Texts.Diff_Versus, 13, "FgMuted"), b);
        }
        UIElement Stat() => ForgeKit.Lines(panel.added, panel.removed, 11.5, 8).With(l => l.VerticalAlignment = VerticalAlignment.Center).Id("fd.diff.stat");
        UIElement FileTree() => Icon(AppIcon.FileTree, model.ShowTree ? Texts.Code_HideTree : Texts.Code_ShowTree, () => model.ShowTree = !model.ShowTree, "tree", model.ShowTree);
        UIElement Stacked() => Icon(AppIcon.StackedView, Texts.Code_Stacked, () => model.Split = false, "stacked", !model.Split);
        UIElement Split() => Icon(AppIcon.SplitView, Texts.Code_Split, () => model.Split = true, "split", model.Split);
        UIElement Options(bool compact)
        {
            var b = Icon(compact ? AppIcon.More : AppIcon.Options, compact ? Texts.Diff_MoreActions : Texts.Code_Options, () => { }, "options");
            return b.Does(() => Activity.ShowMenu(b, OptionItems(compact), true));
        }
        UIElement?[] left, right;
        for (var variant = 0; ; variant++)
        {
            (left, right) = variant switch
            {
                0 => (new UIElement?[] { Repository(), Scope(), Base() }, new UIElement?[]
                {
                    Stat(), FileTree(), Icon(AppIcon.Refresh, Texts.Diff_Refresh, () => _ = model.LoadAsync(), "refresh"),
                    Icon(panel.allExpanded ? AppIcon.CollapseAll : AppIcon.ExpandAll, panel.allExpanded ? Texts.Code_CollapseAll : Texts.Code_ExpandAll, () => model.ExpandAll(!panel.allExpanded), "expandAll"), Bar(), Stacked(), Split(), Bar(),
                    Icon(AppIcon.WrapText, model.Wrap ? Texts.Diff_WrapOff : Texts.Diff_WrapOn, () => model.Wrap = !model.Wrap, "wrap", model.Wrap),
                    Icon(AppIcon.Paragraph, model.IgnoreWhitespace ? Texts.Diff_ShowSpaces : Texts.Diff_IgnoreSpaces, () => _ = model.WhitespaceAsync(!model.IgnoreWhitespace), "spaces", model.IgnoreWhitespace), Options(false),
                }),
                1 => (new UIElement?[] { Repository(), Scope(), Base() }, new UIElement?[] { Stat(), FileTree(), Bar(), Stacked(), Split(), Options(true) }),
                2 => (new UIElement?[] { Scope(), Base() }, new UIElement?[] { Stat(), FileTree(), Bar(), Stacked(), Split(), Options(true) }),
                3 => (new UIElement?[] { Scope(), Base() }, new UIElement?[] { Stat(), Options(true) }),
                _ => (new UIElement?[] { Scope() }, new UIElement?[] { Options(true) }),
            };
            var (a, b) = (Kit.Row(8, left), Kit.Row(2, right));
            var all = Kit.Line(8, ("Auto", a), ("*", new Border()), ("Auto", b));
            all.Measure(new(double.PositiveInfinity, 40));
            if (variant < 4 && toolbar.ActualWidth > 0 && all.DesiredSize.Width > toolbar.ActualWidth - 24) { a.Children.Clear(); b.Children.Clear(); continue; }
            toolbar.Children.Add(all);
            return;
        }
    }

    private static SoftButton Menu(string title, string label, string id, Func<IReadOnlyList<ActivityMenuItem>> items, bool strong)
    {
        var b = new SoftButton { MinHeight = 28, Padding = new Thickness(6, 0, 6, 0), CornerRadius = new CornerRadius(6), Content = Kit.Row(4, Kit.Text(title, 13, strong ? "Fg" : "FgMuted", strong ? FontWeights.Medium : null), Kit.Icon(AppIcon.Expand, 10)) };
        return b.Does(() => Activity.ShowMenu(b, items())).Named(label, "fd.diff." + id);
    }

    private string RepositoryTitle(bool cut)
    {
        var name = allRepositories == false ? model.Repo.Project?.Name is { Length: > 0 } n ? n : Texts.Diff_ProjectFolder : Texts.Diff_AllRepositories;
        return cut ? Rust.DiffClipTitle(name, 20) : name;
    }

    private void Choose(bool all) { allRepositories = all; Draw(); }

    private List<ActivityMenuItem> RepositoryItems() =>
    [
        new("repo.all", Texts.Diff_AllRepositories) { Checked = allRepositories != false, Run = () => Choose(true) },
        new("repo.one", model.Repo.Project?.Name is { Length: > 0 } n ? n : Texts.Diff_ProjectFolder) { SeparatorBefore = true, Checked = allRepositories == false, Run = () => Choose(false) },
    ];

    private List<ActivityMenuItem> ScopeItems() => [.. Rust.DiffScopes().Select(s => new ActivityMenuItem("scope." + s.id, s.title) { Checked = s.id == model.Scope, Run = () => _ = model.ScopeAsync(s.id) })];

    private List<ActivityMenuItem> BaseItems()
    {
        List<ActivityMenuItem> items = [new("base.auto", Texts.Diff_Automatic) { Checked = model.Base == "auto", Run = () => _ = model.CompareAsync("auto") }];
        foreach (var (title, remote) in new[] { (Texts.Diff_Branch, false), (Texts.Diff_Remote, true) })
        {
            var refs = model.Repo.Refs.Where(r => r.Remote == remote).ToList();
            if (refs.Count == 0) continue;
            items.Add(new("base.title." + remote, title) { SeparatorBefore = true, Disabled = true });
            items.AddRange(refs.Select(r => new ActivityMenuItem("base." + r.Name, r.Name) { Checked = model.Base == r.Name, Run = () => _ = model.CompareAsync(r.Name) }));
        }
        return items;
    }

    private List<ActivityMenuItem> OptionItems(bool compact)
    {
        List<ActivityMenuItem> items = [];
        if (compact)
        {
            if (model.Repo.Project is not null) items.Add(new("o.repo", Texts.Publish_Repository) { Items = RepositoryItems() });
            if (panel.targetApplies) items.Add(new("o.base", Texts.Diff_CompareWith.Fill(("title", panel.baseTitle))) { Items = BaseItems() });
            items.Add(new("o.tree", Texts.Code_ShowTree) { SeparatorBefore = items.Count > 0, Checked = model.ShowTree, Run = () => model.ShowTree = !model.ShowTree });
            items.Add(new("o.layout", Texts.Diff_LayoutMenu) { Items = [new("o.stacked", Texts.Diff_StackedMenu) { Checked = !model.Split, Run = () => model.Split = false }, new("o.split", Texts.Diff_SplitMenu) { Checked = model.Split, Run = () => model.Split = true }] });
            items.Add(new("o.wrap", Texts.Diff_WrapMenu) { Checked = model.Wrap, Run = () => model.Wrap = !model.Wrap });
            items.Add(new("o.spaces", Texts.Diff_SpacesMenu) { Checked = model.IgnoreWhitespace, Run = () => _ = model.WhitespaceAsync(!model.IgnoreWhitespace) });
            items.Add(new("o.refresh", Texts.Diff_Refresh) { SeparatorBefore = true, Run = () => _ = model.LoadAsync() });
        }
        items.Add(new("o.tests", Texts.Code_HideTests) { Checked = model.HideTests, Run = () => model.HideTests = !model.HideTests });
        items.Add(new("o.expand", Texts.Code_ExpandAll) { Run = () => model.ExpandAll(true) });
        items.Add(new("o.collapse", Texts.Code_CollapseAll) { Run = () => model.ExpandAll(false) });
        items.Add(new("o.mark", Texts.Diff_MarkAll) { SeparatorBefore = true, Run = () => _ = model.MarkAllAsync(true) });
        items.Add(new("o.unmark", Texts.Diff_UnmarkAll) { Run = () => _ = model.MarkAllAsync(false) });
        if (model.Repo.Project is not null) items.Add(new("o.push", Texts.Diff_Push) { SeparatorBefore = true, Run = () => _ = model.Repo.PushAsync() });
        return items;
    }

    // Above the files

    private UIElement? Hooks() => model.Repo.Hooks is not { } h ? null : new NamedGroup(new Border
    {
        Background = Tokens.Brush("Pill"), Padding = new Thickness(10),
        Child = Kit.Column(6, Kit.Text(h.Title, 12.5, "TextStrong", FontWeights.Medium, wrap: true), Kit.Text(h.Mark, 11, "TextMuted", mono: true),
            Kit.Row(8, SoftButton.Action(Texts.Git_HookApprove, () => _ = model.Repo.ApproveHooksAsync(), true, height: 24).Id("fd.diff.hooks.approve"), SoftButton.Action(Texts.Setting_Cancel, model.Repo.DropHooks, height: 24).Id("fd.diff.hooks.cancel"))),
    }).Named(h.Title, "fd.diff.hooks");

    private UIElement? Conflicts()
    {
        if (model.Conflicts is not { } c) return null;
        var open = c.unresolved > 0;
        return new NamedGroup(new Border
        {
            Background = Tokens.Brush("Pill", 0.6), Padding = new Thickness(12, 8, 12, 8),
            Child = Kit.Line(10, ("Auto", open ? ForgeKit.Mark(AppIcon.Warning, 16, Tokens.Fixed(ForgeKit.Amber)) : Kit.Icon(AppIcon.CheckCircle, 16, "Done")), ("*", Kit.Column(1, Kit.Text(c.title, 12.5, "TextStrong", FontWeights.Medium).Tip(c.title), Kit.Text(c.banner, 11.5, "TextMuted"))),
                ("Auto", SoftButton.Action(open ? Texts.Conflict_Resolve : Texts.Conflict_Review, () => services.Shell.Overlays.Show(GitDialogs.Conflicts, model.ThreadId), open, height: 24).Id("fd.diff.conflicts.open"))),
        }).Named(c.title, "fd.diff.conflicts");
    }

    private NamedGroup Placeholder()
    {
        var text = panel.placeholderText ?? "";
        var column = Kit.Column(10, panel.placeholder == DiffPlaceholder.Loading ? ForgeKit.Ring() : null, Kit.Text(text, 13, "TextMuted", wrap: true),
            panel.placeholder == DiffPlaceholder.Failed ? SoftButton.Action(Texts.Diff_Retry, () => _ = model.LoadAsync(), height: 24) : null);
        foreach (var c in column.Children.Cast<FrameworkElement>()) c.HorizontalAlignment = HorizontalAlignment.Center;
        return new NamedGroup(column.Pad(0, 40, 0, 0)).Named(text, "fd.diff.placeholder");
    }

    // The tree of the files

    private UIElement? Tree()
    {
        if (!model.ShowTree || panel.files.Count == 0) return null;
        var folders = panel.dirs.Count == 0 ? null : ForgeKit.Tiny(panel.anyDirOpen ? AppIcon.CollapseAll : AppIcon.ExpandAll, panel.anyDirOpen ? Texts.Diff_CollapseFolders : Texts.Diff_ExpandFolders, model.ToggleDirs).Id("fd.diff.tree.all");
        var head = Kit.Line(6, ("Auto", Kit.Text(Texts.Diff_Files, 11.5, "TextMuted", FontWeights.Medium)), ("*", Kit.Text($"{panel.files.Count}", 11, "TextDim").Digits()), ("Auto", folders)).With(g => { g.Height = 30; g.Padding = new Thickness(8, 0, 8, 0); });
        var rows = Kit.Column(0, [.. panel.tree.Select(r =>
        {
            UIElement face = r.isDir
                ? Kit.Line(4, ("10", Kit.Icon(r.collapsed ? AppIcon.Next : AppIcon.Expand, 9, "TextMuted")), ("Auto", Kit.Icon(AppIcon.Folder, 13, "TextMuted")), ("*", Kit.Text(r.name, 12, "Text")))
                : Kit.Line(4, ("10", new Border()), ("Auto", Status(r.icon!.status, 12)), ("*", Kit.Text(r.name, 12, "Text").Tip(r.path)));
            return SoftButton.OfRow(((Grid)face).With(g => g.Padding = new Thickness(6 + 12 * r.depth, 0, 6, 0)), () => { if (r.isDir) model.ToggleDir(r.path); else model.Open(r.path); }, 24, 4)
                .Named(r.isDir ? Texts.Diff_Folder.Fill(("name", r.name)) : r.name, "fd.diff.tree." + r.path).State(r.isDir ? r.collapsed ? "collapsed" : "expanded" : "");
        })]);
        return new NamedGroup(new Border { BorderBrush = Tokens.Brush("Hairline"), BorderThickness = new Thickness(0, 0, 1, 0), Child = Kit.Stack(0, ("Auto", head), ("*", new ScrollViewer { Content = rows, IsTabStop = false })) }).Named(Texts.Diff_Files, "fd.diff.tree");
    }

    private static RoleIcon Status(DiffStatus status, double size) => status switch
    {
        DiffStatus.Added => ForgeKit.Mark(AppIcon.FileAdded, size, DiffInk.Added), DiffStatus.Deleted => ForgeKit.Mark(AppIcon.FileRemoved, size, DiffInk.Removed),
        DiffStatus.Renamed => ForgeKit.Mark(AppIcon.FileRenamed, size, Tokens.Brush("Working")), _ => ForgeKit.Mark(AppIcon.FileChanged, size, Tokens.Fixed(0xE0A14A)),
    };

    // The files and their lines

    private async Task ShowAsync()
    {
        var (now, document, split) = (panel, model.Document, model.Split);
        if (document is null) return;
        list.Look.Wrap = model.Wrap;
        await list.ShowAsync(() =>
        {
            var items = new List<DiffItem>();
            if (now.hiddenTestsTitle is { } hidden) items.Add(new ViewItem("hidden", hidden, () => Hidden(hidden)));
            foreach (var f in now.files)
            {
                items.Add(new ViewItem("file:" + f.path, f, () => Head(f)));
                if (!f.expanded) continue;
                foreach (var (h, n) in document.Rows(f.path, split).Select((h, n) => (h, n)))
                {
                    items.Add(new HunkItem(f.path, h.header, "", "", $"hunk:{f.path}#{n}"));
                    foreach (var row in h.rows)
                    {
                        items.Add(new LineItem(f.path, row, split, (row.left ?? row.right)!.key));
                        foreach (var cell in new[] { row.left, row.right }) if (cell is not null) Under(items, f.path, cell);
                    }
                }
                items.Add(new ViewItem("comment:" + f.path, null, () => FileField(f.path)));
            }
            return items;
        });
        list.Repaint();
        if (pending is not { } path) return;
        pending = null;
        services.Post(() => list.GoTo("file:" + path));
    }

    private void Under(List<DiffItem> items, string path, DiffCell cell)
    {
        var said = model.CommentsOn(cell.key);
        for (var i = 0; i < said.Count; i++)
        {
            var c = said[i];
            items.Add(new ViewItem($"said:{cell.key}#{i}", c, () => Said(c)));
        }
        if (model.Writing == cell.key) items.Add(new ViewItem("write:" + cell.key, null, () => Write(path, cell)));
    }

    private Grid Hidden(string title) => Kit.Line(6, ("Auto", Kit.Icon(AppIcon.EyeOff, 13, "TextMuted")), ("*", new Border()), ("Auto", ForgeKit.Link(title, () => model.HideTests = false))).With(g => { g.MinHeight = 28; g.Padding = new Thickness(12, 0, 12, 0); });

    private FrameworkElement Head(DiffFileRow f)
    {
        var (path, open) = (f.path, f.expanded);
        var name = open ? Texts.Diff_Collapse : Texts.Diff_Expand;
        var face = Kit.Line(4, ("12", Kit.Icon(open ? AppIcon.Expand : AppIcon.Next, 10, "TextMuted")), ("Auto", Status(f.icon.status, 13)), ("*", PullPageView.PathText(path, 13, "Text").With(t => t.FontFamily = FontFamily.XamlAutoFontFamily)));
        var b = SoftButton.OfRow(face, () => model.Toggle(path), 32, 0).Tip(name).Named($"{name}, {path}", "fd.diff.file." + path);
        var line = Kit.Line(4, ("*", b), ("Auto", ForgeKit.Tiny(AppIcon.Copy, Texts.Diff_CopyPath, () => model.Copy(path)).Named($"{Texts.Diff_CopyPath}, {path}")), ("Auto", f.viewed ? Kit.Icon(AppIcon.Eye, 12, "TextDim").Tip(Texts.Code_IsViewed).Named(Texts.Code_IsViewed) : null),
            ("Auto", ForgeKit.Lines(f.added, f.removed, 11.5, 8).With(l => l.VerticalAlignment = VerticalAlignment.Center))).With(g => { g.Padding = new Thickness(12, 0, 12, 0); g.Background = Tokens.Clear; });
        line.ContextRequested += (_, e) =>
        {
            Activity.Menu(FileMenu(f)).ShowAt(line, new Microsoft.UI.Xaml.Controls.Primitives.FlyoutShowOptions { Position = e.TryGetPosition(line, out var at) ? at : null });
            e.Handled = true;
        };
        return line;
    }

    private List<ActivityMenuItem> FileMenu(DiffFileRow f) =>
    [
        new("f.toggle", f.expanded ? Texts.Diff_CollapseFile : Texts.Diff_ExpandFile) { Run = () => model.Toggle(f.path) },
        new("f.copy", Texts.Diff_CopyPath) { Icon = AppIcon.Copy, Run = () => model.Copy(f.path) },
        .. model.AbsolutePath(f.path) is { } full ? new ActivityMenuItem[] { new("f.absolute", Texts.Diff_CopyAbsolute) { Icon = AppIcon.Copy, Run = () => model.Copy(full) } } : [],
        new("f.viewed", f.viewed ? Texts.Diff_Unmark : Texts.Diff_Mark) { Icon = f.viewed ? AppIcon.EyeOff : AppIcon.Eye, SeparatorBefore = true, Run = () => _ = model.MarkViewedAsync(f.path) },
    ];

    private IReadOnlyList<ActivityMenuItem> LineMenu(string path, DiffCell line) =>
    [
        new("l.comment", Texts.Diff_AddCommentMenu) { Icon = AppIcon.Comment, Run = () => model.Write(line.key) },
        new("l.copy", Texts.Code_CopyLine) { Icon = AppIcon.Copy, Run = () => model.Copy(line.text) },
    ];

    private Border Said(DiffLineComment c) => new Border
    {
        Margin = new Thickness(10, 4, 10, 4), CornerRadius = new CornerRadius(8), Padding = new Thickness(10, 8, 8, 8), Background = Tokens.Brush("ComposerBg"), BorderBrush = Tokens.Brush("ComposerBorder"), BorderThickness = new Thickness(1),
        Child = Kit.Line(8, ("Auto", Kit.Icon(AppIcon.Comment, 13, "Working").With(i => i.VerticalAlignment = VerticalAlignment.Top)), ("*", Kit.Text(c.text, 12.5, "Text", wrap: true)), ("Auto", ForgeKit.Tiny(AppIcon.Delete, Texts.Diff_DeleteComment, () => model.Delete(c)))),
    }.Named(Texts.Diff_CommentLabel.Fill(("text", c.text)));

    private Border Write(string path, DiffCell line)
    {
        var box = ForgeKit.Editor("", Texts.Review_Placeholder, Texts.Diff_AddComment, 32, 170, 12.5).Id("fd.diff.comment");
        var send = SoftButton.Action(Texts.Pull_Comment, () => model.Comment(path, line, box.Lines()), true, height: 24).Id("fd.diff.comment.send");
        send.IsEnabled = false;
        box.TextChanged += (_, _) => send.IsEnabled = box.Text.Trim().Length > 0;
        box.PreviewKeyDown += (_, e) =>
        {
            // Enter sends, Shift+Enter makes a line.
            if (e.Key == VirtualKey.Enter && !ChatViews.RowSurface.Down(VirtualKey.Shift)) model.Comment(path, line, box.Lines()); else if (e.Key == VirtualKey.Escape) model.Write(null); else return;
            e.Handled = true;
        };
        box.Loaded += (_, _) => box.Focus(FocusState.Programmatic);
        return new Border
        {
            Margin = new Thickness(10, 4, 10, 4), CornerRadius = new CornerRadius(8), Padding = new Thickness(10), Background = Tokens.Brush("ComposerBg"), BorderBrush = Tokens.Brush("ComposerBorder"), BorderThickness = new Thickness(1),
            Child = Kit.Column(8, box, Kit.Row(8, SoftButton.Ghost(Texts.Setting_Cancel, () => model.Write(null), text: "TextMuted"), send).With(r => r.HorizontalAlignment = HorizontalAlignment.Right)),
        };
    }

    private TextBox FileField(string path)
    {
        var name = Texts.Diff_CommentOn.Fill(("path", path));
        var box = Fields.Text("", name, double.NaN, height: 32);
        box.FontSize = 12.5;
        box.CornerRadius = new CornerRadius(0);
        box.BorderThickness = new Thickness(0, 0, 0, 1);
        box.BorderBrush = Tokens.Brush("Hairline");
        box.Background = Tokens.Clear;
        box.KeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Enter || box.Text.Trim().Length == 0) return;
            _ = model.CommentFileAsync(path, box.Text);
            box.Text = "";
            e.Handled = true;
        };
        return box.Id("fd.diff.fileComment." + path);
    }
}
