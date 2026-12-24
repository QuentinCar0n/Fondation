using Fondation.App.Controls;
using Fondation.App.Documents;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;
using Windows.System;
using Rows = Fondation.App.Conversation.Rows;

namespace Fondation.App.Surfaces;

/// <summary>
/// The files of the project (FilesExplorerView): a search, then the open file, the results or the tree.
/// </summary>
internal sealed partial class FilesSurface : GroupView
{
    private const double RowHeight = 24;
    private readonly AppServices services;
    private readonly FilesModel model;
    private readonly TextBox field;
    private readonly SoftButton clear, expand;
    private readonly ProgressRing ring = new() { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0 };
    private readonly ItemsRepeater tree;
    private readonly ScrollViewer treeScroll;
    private readonly ContentPresenter note = new() { HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 40, 0, 0) };
    private readonly Grid treeHost, body = new();
    private readonly ScrollViewer results = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    private readonly Border foot = new() { VerticalAlignment = VerticalAlignment.Bottom, HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 0, 0, 14), IsHitTestVisible = false };
    private readonly FilePreview preview;
    private List<FileTreeRow> rows = [];
    private string? said, shown;
    private bool writing;

    public FilesSurface(AppServices services, FilesModel model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        preview = new FilePreview(services, model, HostMenu);
        field = new TextBox { FontSize = 13, BorderThickness = new Thickness(0), Background = Tokens.Clear, MinHeight = 0, Padding = new Thickness(0, 6, 0, 6), VerticalAlignment = VerticalAlignment.Center };
        field.Bare();
        field.TextChanged += (_, _) => { if (!writing) _ = model.SetQueryAsync(field.Text); };
        field.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == VirtualKey.Enter) { if (model.Searches && model.Hits.Count > 0) _ = model.OpenAsync(model.Hits[0].Path); }
            else if (e.Key == VirtualKey.Escape) { field.Text = ""; tree!.Focus(FocusState.Programmatic); }
            else return;
            e.Handled = true;
        };
        clear = SoftButton.OfIcon(AppIcon.Error, Texts.Files_ClearSearch, () => { field.Text = ""; field.Focus(FocusState.Programmatic); }, 26, 13, "TextMuted");
        var refresh = SoftButton.OfIcon(AppIcon.Refresh, Texts.Files_Refresh, () => { _ = model.RefreshAsync(); }, 26, 13, "TextMuted").Id("fd.files.refresh");
        expand = SoftButton.OfIcon(AppIcon.UpDown, Texts.Files_ExpandAll, () => { _ = model.ExpandOrCollapseAsync(); }, 26, 13, "TextMuted").Id("fd.files.expand");
        var bar = Kit.Line(6, ("Auto", Kit.Icon(AppIcon.Search, 12, "TextMuted")), ("*", field), ("Auto", ring), ("Auto", clear), ("Auto", refresh), ("Auto", expand)).With(g => { g.Height = 40; g.Padding = new Thickness(14, 0, 8, 0); });

        tree = new ItemsRepeater { Layout = new StackLayout(), ItemTemplate = new LineFactory(i => Row(rows[i])), IsTabStop = false };
        treeScroll = new ScrollViewer { Content = tree, Padding = new Thickness(0, 4, 0, 4), VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        treeHost = new Grid { Children = { treeScroll, note } };
        AutomationProperties.SetLiveSetting(foot, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        Content = new Grid { Children = { Kit.Stack(0, ("Auto", bar), ("Auto", Kit.Rule("Border")), ("*", body)), foot } };
        this.Named(Texts.Files_Surface, "fd.files.surface");
        this.While(() => { model.Changed += Draw; Draw(); }, () => model.Changed -= Draw);
    }

    private void Draw()
    {
        var name = Texts.Files_SearchIn.Fill(("project", model.ProjectName));
        field.PlaceholderText = name;
        field.Named(name, "fd.files.query");
        if (field.Text != model.Query) { writing = true; field.Text = model.Query; writing = false; }
        ring.Shown(model.Searching || model.Expanding);
        clear.Shown(model.Query.Length > 0);
        var view = model.Tree;
        var words = view.anyOpen ? Texts.Files_CollapseAll : Texts.Files_ExpandAll;
        expand.Tip(words).Named(words, "fd.files.expand");
        expand.IsEnabled = model.File is null && model.Query.Length == 0;
        expand.Opacity = expand.IsEnabled ? 1 : 0.4;

        if (!rows.SequenceEqual(view.rows))
        {
            var moved = rows.Count != view.rows.Count || !rows.Select(r => r.path).SequenceEqual(view.rows.Select(r => r.path));
            var before = rows;
            rows = view.rows;
            if (moved || tree.ItemsSource is null) tree.ItemsSource = Enumerable.Range(0, rows.Count).ToList();
            else for (var i = 0; i < rows.Count; i++) if (rows[i] != before[i] && tree.TryGetElement(i) is ContentPresenter place) place.Content = Row(rows[i]);
        }
        note.Content = view.message is not { } message || model.ProjectId is null ? null
            : Kit.Row(8, view.loading ? new ProgressRing { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0 } : null, Kit.Text(message, 13, "TextMuted")).With(r => r.HorizontalAlignment = HorizontalAlignment.Center);

        if (model.File is null && model.Searches) results.Content = Results();
        Foot();
        var now = model.File is not null ? model.Beside ? "beside" : "file" : model.Searches ? "results" : "tree";
        if (now == shown) return;
        shown = now;
        body.Children.Clear();
        body.ColumnDefinitions.Clear();
        Grid.SetColumn(preview, 0);
        if (model.File is not null)
        {
            if (model.Beside)
            {
                var rule = new Border { Width = 1, Background = Tokens.Brush("Border") };
                Grid.SetColumn(rule, 1);
                Grid.SetColumn(preview, 2);
                foreach (var width in new[] { new GridLength(180), GridLength.Auto, new GridLength(1, GridUnitType.Star) }) body.ColumnDefinitions.Add(new() { Width = width });
                body.Children.Add(treeHost);
                body.Children.Add(rule);
            }
            body.Children.Add(preview);
        }
        else body.Children.Add(model.Searches ? results : treeHost);
    }

    /// <summary>"Could not read file" for a moment, or "Checking file access..." while a file does not come.</summary>
    private void Foot()
    {
        var checking = model.Toast is null && model.Reading is { } path && model.File?.Path != path;
        var words = model.Toast ?? (checking ? model.Checking : null);
        if (words == said) return;
        said = words;
        foot.Child = words is null ? null : Kit.Box(Kit.Row(6, checking ? new ProgressRing { Width = 12, Height = 12, MinWidth = 0, MinHeight = 0 } : null,
            Kit.Text(words, checking ? 12 : 12.5, checking ? "TextMuted" : "TextStrong", checking ? null : Microsoft.UI.Text.FontWeights.Medium)), "ComposerBg", checking ? null : "Border", 16, new Thickness(12, 7, 12, 7));
        foot.Named(words ?? "", "fd.files.toast");
        if (words is not null) Motion.FadeIn(foot);
    }

    internal static FluentIcons.WinUI.SymbolIcon IconOf(FileIcon icon) => Rows.Symbol(icon.symbol, 13, "TextMuted").With(i =>
    {
        if (icon.tint is FileTint.Added) i.Foreground = Tokens.Brush("Added");
        else if (icon.tint is FileTint.Color c) i.Foreground = Tokens.Fixed(c.rgb);
    });

    private FrameworkElement Row(FileTreeRow r)
    {
        var left = 16 + r.depth * 16.0;
        if (r.note is { } note) return Kit.Text(note, 12, "TextMuted").With(t => { t.Height = RowHeight; t.Padding = new Thickness(left + 18, 4, 0, 0); });
        var mark = r.icon is { } icon ? IconOf(icon) : Kit.Icon(r.open ? AppIcon.FolderOpen : AppIcon.FolderClosed, 11, "TextMuted");
        var line = Kit.Line(6, ("14", mark.With(m => m.HorizontalAlignment = HorizontalAlignment.Center)), ("*", Kit.Text(r.name, 13, r.dimmed ? "TextMuted" : "Text"))).With(g => g.Padding = new Thickness(left, 0, 12, 0));
        var row = SoftButton.OfRow(line, () => { if (r.isDir) model.Toggle(r.path); else _ = model.OpenAsync(r.path); }, RowHeight, 0).Named(r.name, "fd.files.row").State(r.isDir ? r.open ? Texts.Setting_Expanded : Texts.Setting_Collapsed : r.selected ? Texts.Question_Selected : "");
        if (r.selected) row.Chosen(true).Background = Tokens.Brush("Pill");
        row.Height = RowHeight;
        AutomationProperties.SetLevel(row, (int)r.depth + 1);
        Menu(row, r.path, r.isDir);
        // The arrows of a tree: right opens a folder, left closes it.
        if (r.isDir) row.KeyDown += (_, e) => { if (e.Key == (r.open ? VirtualKey.Left : VirtualKey.Right)) { e.Handled = true; model.Toggle(r.path); } };
        return row;
    }

    private StackPanel Results()
    {
        var list = Kit.Column(0).With(c => c.Padding = new Thickness(0, 4, 0, 4));
        foreach (var hit in model.Hits)
        {
            var line = Kit.Line(6, ("14", IconOf(Rust.FileIcon(hit.Name))), ("Auto", Kit.Text(hit.Name, 13)), ("*", hit.Folder.Length == 0 ? null : Kit.Text(hit.Folder, 12, "TextMuted"))).With(g => g.Padding = new Thickness(16, 0, 16, 0));
            var row = SoftButton.OfRow(line, () => { _ = model.OpenAsync(hit.Path); }, RowHeight, 0).Named(hit.Path, "fd.files.hit").Tip(hit.Path);
            Menu(row, hit.Path, false);
            list.Children.Add(row);
        }
        if (!model.Searching && model.Hits.Count == 0) list.Children.Add(Kit.Text(Texts.Files_NoMatch.Fill(("query", model.Query)), 13, "TextMuted", wrap: true).With(t => { t.HorizontalAlignment = HorizontalAlignment.Center; t.Margin = new Thickness(16); }).Id("fd.files.none"));
        list.Children.Add(SoftButton.OfRow(Kit.Row(6, Rows.Symbol("text.magnifyingglass", 13, "TextMuted"), Kit.Text(Texts.Files_InContents, 12.5, "TextMuted")).With(r => r.Padding = new Thickness(16, 0, 16, 0)), () => { _ = model.SearchContentsAsync(); }, 28, 0)
            .Named(Texts.Files_InContents, "fd.files.contents"));
        if (model.Contents is not { } found) return list;
        TextBlock Say(string text, string id) => Kit.Text(text, 12.5, "TextMuted", wrap: true).With(t => t.Margin = new Thickness(16, 4, 16, 4)).Id(id);
        if (found.Count == 0) list.Children.Add(Say(Texts.Files_NoContents, "fd.files.contents.none"));
        if (found.Count >= FilesModel.MostContents) list.Children.Add(Say(Texts.Files_MoreContents, "fd.files.contents.more"));
        foreach (var hit in found)
        {
            var place = $"{hit.Path}:{hit.Line}";
            var lines = Kit.Column(1, Kit.Text(place, 12.5), Kit.Text(hit.Text, 11.5, "TextMuted", mono: true)).With(c => c.Padding = new Thickness(16, 4, 16, 4));
            list.Children.Add(SoftButton.OfRow(lines, () => { _ = model.OpenAsync(hit.Path, hit.Line, model.Query); }, 40, 0).Named($"{place}, {hit.Text.Trim()}", "fd.files.content"));
        }
        return list;
    }

    // The menus

    private void Menu(SoftButton row, string path, bool folder)
    {
        // Made when it opens: whether the file is on this PC is asked then.
        row.ContextRequested += (at, e) =>
        {
            e.Handled = true;
            var t = model.TextsOf(path);
            var menu = new MenuFlyout();
            if (!folder) menu.Items.Add(TerminalSurface.Item(Texts.Files_OpenPreview, () => { _ = model.OpenAsync(path); }));
            if (!folder) menu.Items.Add(new MenuFlyoutSeparator());
            menu.Items.Add(TerminalSurface.Item(Texts.Folders_CopyPath, () => model.Copy(t.path, t.copyPathFailed)));
            menu.Items.Add(TerminalSurface.Item(Texts.Files_CopyRelative, () => model.Copy(t.relativePath, t.copyPathFailed)));
            menu.Items.Add(TerminalSurface.Item(Texts.Files_CopyMention, () => model.Copy(t.mention, t.copyMentionFailed)));
            menu.Items.Add(TerminalSurface.Item(Texts.Media_AddToChat, () => model.AddToChat(path), services.Conversation.Composer is not null));
            HostMenu(menu, path, folder);
            menu.ShowAt(row, new Microsoft.UI.Xaml.Controls.Primitives.FlyoutShowOptions { Position = e.TryGetPosition(row, out var p) ? p : null });
        };
    }

    /// <summary>What needs the file on this PC.</summary>
    private void HostMenu(MenuFlyout menu, string path, bool folder)
    {
        if (model.OnThisPc(path) is not { } full) return;
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(TerminalSurface.Item(Texts.Markdown_Reveal, () => Platform.WindowsFiles.Reveal(full)));
        if (folder) return;
        menu.Items.Add(TerminalSurface.Item(Texts.Files_Download, () => { _ = FileActions.DownloadAsync(services, full); }));
        var with = new MenuFlyoutSubItem { Text = Texts.Files_OpenWith };
        var apps = FileActions.Apps(full);
        foreach (var app in apps) with.Items.Add(TerminalSurface.Item(app.IsDefault ? Texts.Files_DefaultMark.Fill(("app", app.Name)) : app.Name, app.Open));
        if (apps.Count == 0) with.Items.Add(TerminalSurface.Item(Texts.Files_DefaultApp, () => services.OpenFile(full)));
        menu.Items.Add(with);
    }
}
