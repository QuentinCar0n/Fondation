using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Documents;
using Fondation.App.Markdown;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;
using Windows.System;
using Rows = Fondation.App.Conversation.Rows;

namespace Fondation.App.Surfaces;

/// <summary>The open file (filePreview): the way to it, its buttons, "Find in file", then its drawing, its source or an editor.</summary>
internal sealed partial class FilePreview : UserControl
{
    private readonly AppServices services;
    private readonly FilesModel model;
    private readonly Action<MenuFlyout, string, bool> hostMenu;
    private readonly ContentPresenter head = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private readonly ContentPresenter body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch };
    private readonly TextBox find;
    private readonly TextBlock counter = Kit.Text("", 11.5, "TextMuted").Digits().Id("fd.files.find.count");
    private readonly SoftButton previous, next;
    private readonly Grid bar;
    private SourceText? source;
    private SourceView? lines;
    private TextBox? editor;
    private (OpenFile? File, FilePane? Pane, bool Wrap) drawn;
    private bool copied;

    public FilePreview(AppServices services, FilesModel model, Action<MenuFlyout, string, bool> hostMenu)
    {
        (this.services, this.model, this.hostMenu) = (services, model, hostMenu);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        find = new TextBox { PlaceholderText = Texts.Files_Find, FontSize = 12.5, BorderThickness = new Thickness(0), Background = Tokens.Clear, MinHeight = 0, Padding = new Thickness(0, 5, 0, 5), VerticalAlignment = VerticalAlignment.Center }.Named(Texts.Files_Find, "fd.files.find");
        foreach (var key in new[] { "TextControlBackgroundPointerOver", "TextControlBackgroundFocused" }) find.Resources[key] = Tokens.Clear;
        find.TextChanged += (_, _) => Search(0);
        find.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == VirtualKey.Enter) Search(1);
            else if (e.Key == VirtualKey.Escape) Find(false);
            else return;
            e.Handled = true;
        };
        previous = SoftButton.OfIcon(AppIcon.Collapse, Texts.Files_PreviousMatch, () => Search(-1), 24, 12, "TextMuted").Id("fd.files.find.previous");
        next = SoftButton.OfIcon(AppIcon.Expand, Texts.Files_NextMatch, () => Search(1), 24, 12, "TextMuted").Id("fd.files.find.next");
        var close = SoftButton.OfIcon(AppIcon.Close, Texts.Files_CloseFind, () => Find(false), 24, 11, "TextMuted");
        bar = Kit.Stack(0, ("32", Kit.Line(4, ("Auto", Kit.Icon(AppIcon.Search, 12, "TextMuted")), ("*", find), ("Auto", counter), ("Auto", previous), ("Auto", next), ("Auto", close))
            .With(g => g.Padding = new Thickness(10, 0, 10, 0))), ("Auto", Kit.Rule("Border"))).Shown(false);
        AutomationProperties.SetLiveSetting(counter, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        Content = Kit.Stack(0, ("Auto", head), ("Auto", Kit.Rule("Border")), ("Auto", bar), ("*", body));
        // The keys of the file, while the keyboard is in the panel.
        PreviewKeyDown += (_, e) =>
        {
            if (!ChatViews.RowSurface.Down(VirtualKey.Control) || ChatViews.RowSurface.Down(VirtualKey.Shift) || ChatViews.RowSurface.Down(VirtualKey.Menu)) return;
            if (e.Key == VirtualKey.F && model.State?.canFind == true) Find(true);
            else if (e.Key == VirtualKey.S && model.Editing && editor is not null) _ = model.SaveAsync(Plain(editor.Text));
            else return;
            e.Handled = true;
        };
        this.While(() => { model.FileChanged += Draw; model.PlaceAsked += Go; Draw(); }, () => { model.FileChanged -= Draw; model.PlaceAsked -= Go; });
    }

    private void Draw()
    {
        if (model.File is not { } f || model.State is not { } state)
        {
            (drawn, source, lines, editor, body.Content, head.Content) = (default, null, null, null, null, null);
            bar.Shown(false);
            return;
        }
        if (drawn.File?.Path != f.Path) { find.Text = ""; bar.Shown(false); }
        head.Content = Head(f, state);
        if (!state.canFind) bar.Shown(false);
        var now = (f, state.pane, model.Wrap);
        if (drawn == now) return;
        if (drawn.File?.Text != f.Text || drawn.File?.Path != f.Path) source = null;
        drawn = now;
        (lines, editor) = (null, null);
        body.Content = Pane(f, state);
        if (bar.Visibility == Visibility.Visible) Search(0);
    }

    // The bar

    private Grid Head(OpenFile f, FilePreviewState state)
    {
        var words = model.Beside ? Texts.Files_HideTree : Texts.Files_ShowTree;
        var beside = SoftButton.OfIcon(AppIcon.ToggleSidebar, words, model.ToggleBeside, 24, 13, model.Beside ? "TextStrong" : "TextMuted").Id("fd.files.beside");
        var buttons = Kit.Row(2);
        if (model.Editing)
        {
            buttons.Spacing = 6;
            buttons.Children.Add(SoftButton.Ghost(Texts.Files_Cancel, () => model.Edit(false), size: 12.5, text: "TextMuted").Id("fd.files.cancel"));
            buttons.Children.Add(SoftButton.Ghost(Texts.Files_Save, () => { if (editor is not null) _ = model.SaveAsync(Plain(editor.Text)); }, size: 12.5, text: "TextStrong").Tip($"{Texts.Files_Save} (Ctrl+S)").Id("fd.files.save"));
        }
        else Buttons(buttons, f, state);
        return Kit.Line(6, ("Auto", beside), ("*", Way(f.Path)), ("Auto", buttons)).With(g => { g.Height = 36; g.Padding = new Thickness(8, 0, 6, 0); });
    }

    private void Buttons(StackPanel buttons, OpenFile f, FilePreviewState state)
    {
        void Add(string symbol, string tip, string id, Action run) =>
            buttons.Children.Add(new SoftButton { Width = 26, Height = 26, Content = Rows.Symbol(symbol, 13, "TextMuted") }.Colors(null, "Fg06").Does(run).Tip(tip).Named(tip, id));
        var kind = Rust.FilePreviewer(f.Path, f.IsBinary);
        if (state.toggle is { } toggle) Add(model.Rendered ? "chevron.left.forwardslash.chevron.right" : kind is FilePreviewer.Csv ? "tablecells" : "eye", toggle, "fd.files.rendered", model.ToggleRendered);
        if (state.pane is FilePane.Source)
        {
            buttons.Children.Add(SoftButton.OfIcon(AppIcon.WrapText, model.Wrap ? Texts.Files_NoWrap : Texts.Files_Wrap, model.ToggleWrap, 26, 13, "TextMuted", active: model.Wrap).Id("fd.files.wrap"));
            buttons.Children.Add(SoftButton.OfIcon(AppIcon.Search, $"{Texts.Files_Find} (Ctrl+F)", () => Find(bar.Visibility != Visibility.Visible), 26, 13, "TextMuted").Named(Texts.Files_Find, "fd.files.find.open"));
        }
        if (model.OnThisPc(f.Path) is { } full)
        {
            if (kind is FilePreviewer.Html) Add("globe", Texts.Files_InBrowser, "fd.files.browser", () => services.Conversation.OpenInBrowser(new Uri(full).AbsoluteUri));
            buttons.Children.Add(SoftButton.OfIcon(AppIcon.Download, Texts.Files_SaveFile, () => _ = FileActions.SaveAsync(services, full), 26, 13, "TextMuted").Id("fd.files.saveAs"));
        }
        if (!f.IsBinary) buttons.Children.Add(SoftButton.OfIcon(copied ? AppIcon.Check : AppIcon.Copy, Texts.Files_CopyContents, () => _ = CopyAsync(f), 26, 13, "TextMuted").Id("fd.files.copy"));
        var more = SoftButton.OfIcon(AppIcon.More, Texts.Files_Actions, null, 26, 13, "TextMuted").Id("fd.files.actions");
        more.Does(() => More(f, state).ShowAt(more));
        buttons.Children.Add(more);
    }

    private MenuFlyout More(OpenFile f, FilePreviewState state)
    {
        var t = model.TextsOf(f.Path);
        var menu = new MenuFlyout();
        void Add(string title, Action run, bool on = true) => menu.Items.Add(TerminalSurface.Item(title, run, on));
        Add(Texts.Media_AddToChat, () => model.AddToChat(f.Path), services.Conversation.Composer is not null);
        Add(Texts.Folders_CopyPath, () => model.Copy(t.path, t.copyPathFailed));
        Add(Texts.Files_CopyMention, () => model.Copy(t.mention, t.copyMentionFailed));
        if (state.canEdit)
        {
            Add(Texts.Files_CopyContents, () => _ = CopyAsync(f));
            menu.Items.Add(new MenuFlyoutSeparator());
            Add(Texts.Files_Edit, () => model.Edit(true));
        }
        Add(Texts.Provider_Refresh, () => _ = model.OpenAsync(f.Path));
        hostMenu(menu, f.Path, false);
        return menu;
    }

    private async Task CopyAsync(OpenFile f)
    {
        if (!services.Copy(f.Text, "")) return;
        copied = true;
        Draw();
        await Task.Delay(1_200);
        copied = false;
        Draw();
    }

    /// <summary>Each folder opens in the tree. A long way keeps its end.</summary>
    private Grid Way(string path)
    {
        var parts = path.Split('/', StringSplitOptions.RemoveEmptyEntries);
        var cells = new List<(string, UIElement?)>();
        // The two folders nearest to the file: there is no room for more in the panel.
        var first = Math.Max(0, parts.Length - 3);
        if (first > 0) cells.Add(("Auto", Kit.Text("…", 12.5, "TextMuted").Tip(path)));
        for (var i = first; i < parts.Length; i++)
        {
            if (cells.Count > 0) cells.Add(("Auto", Kit.Icon(AppIcon.Next, 9, "TextDim")));
            if (i == parts.Length - 1) { cells.Add(("*", Kit.Text(parts[i], 12.5, "TextStrong", FontWeights.Medium).Tip(path).Id("fd.files.name"))); continue; }
            var folder = string.Join('/', parts[..(i + 1)]);
            var b = new SoftButton { MinHeight = 24, MaxWidth = 110, Padding = new Thickness(2, 0, 2, 0), CornerRadius = new CornerRadius(4), Content = Kit.Text(parts[i], 12.5, "TextMuted") };
            cells.Add(("Auto", b.Colors(null, "Fg06").Does(() => _ = model.BrowseAsync(folder)).Tip(Texts.Files_Browse).Named(parts[i], "fd.files.folder")));
        }
        return Kit.Line(3, [.. cells]).With(g => g.VerticalAlignment = VerticalAlignment.Center);
    }

    // What the file is

    private FrameworkElement Pane(OpenFile f, FilePreviewState state)
    {
        var context = new MarkdownContext(services, services.Shell.ThreadId);
        switch (state.pane)
        {
            case FilePane.Image: return new ImageView(f);
            case FilePane.Pdf: return new PdfView(f.Bytes!);
            case FilePane.Document d: return DocumentPreview.Of(d.kind, f.Bytes!, services);
            case FilePane.Hex: return new HexView(f.Bytes!);
            case FilePane.Placeholder:
                FrameworkElement what = f.Loading ? new ProgressRing { Width = 16, Height = 16 } : Center(Texts.Doc_None);
                return Kit.Column(6, Kit.Icon(AppIcon.File, 20, "TextMuted"), what, Center(state.binaryNote)).With(c => c.VerticalAlignment = VerticalAlignment.Center).Id("fd.files.binary");
            case FilePane.Editor: return editor = Editor(f);
            case FilePane.Mermaid: return Scroll(new MermaidView(f.Text, context, 13));
            case FilePane.Html: return ClosedWebView.Of(f.Text, services).Named(f.Path, "fd.files.page");
            case FilePane.Csv: return Table(f.Text);
            case FilePane.Markdown: return Scroll(new MarkdownView(context, services.Theme.TextSize(14)).With(m => m.Set(f.Text))).Id("fd.files.markdown");
            default:
                source ??= Read(f);
                return lines = new SourceView(source, model.Wrap);
        }
    }

    // The size has its type: a plain number would be taken for the address of an object of the core.
    private static SourceText Read(OpenFile f) => new(f.Text, f.Size);

    private static TextBox Editor(OpenFile f)
    {
        var box = new TextBox
        {
            Text = f.Text, AcceptsReturn = true, IsSpellCheckEnabled = false, TextWrapping = TextWrapping.NoWrap, FontFamily = Families.Mono, FontSize = 12, BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius(0), Background = Tokens.Clear, Padding = new Thickness(12, 8, 12, 8), VerticalAlignment = VerticalAlignment.Stretch,
        }.Named(f.Path, "fd.files.editor");
        foreach (var key in new[] { "TextControlBackgroundPointerOver", "TextControlBackgroundFocused" }) box.Resources[key] = Tokens.Clear;
        ScrollViewer.SetHorizontalScrollBarVisibility(box, ScrollBarVisibility.Auto);
        ScrollViewer.SetVerticalScrollBarVisibility(box, ScrollBarVisibility.Auto);
        box.Loaded += (_, _) => box.Focus(FocusState.Programmatic);
        return box;
    }

    private static TextBlock Center(string text) => Kit.Text(text, 13, "TextMuted", wrap: true).With(t => { t.HorizontalAlignment = HorizontalAlignment.Center; t.TextAlignment = TextAlignment.Center; });

    private static ScrollViewer Scroll(FrameworkElement view) => new() { Content = view, Padding = new Thickness(16), VerticalScrollBarVisibility = ScrollBarVisibility.Auto };

    private static ScrollViewer Table(string text)
    {
        var rows = Rust.CsvTable(text);
        var width = rows.Count == 0 ? 0 : rows.Max(r => r.Count);
        var list = new ItemsRepeater { Layout = new StackLayout(), Margin = new Thickness(12), HorizontalAlignment = HorizontalAlignment.Left };
        // The columns are as wide as their longest text: measured once, since only the rows on screen are made.
        var widths = Enumerable.Range(0, width).Select(c =>
        {
            var longest = rows.Select(r => c < r.Count ? r[c] : "").MaxBy(t => t.Length) ?? "";
            var probe = Kit.Text(longest, 12, weight: FontWeights.SemiBold);
            probe.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
            return Math.Clamp(Math.Ceiling(probe.DesiredSize.Width) + 20, 60, 480);
        }).ToList();
        list.ItemTemplate = new LineFactory(y =>
        {
            var line = Kit.Row(0);
            for (var x = 0; x < width; x++)
            {
                line.Children.Add(new Border
                {
                    Width = widths[x], MinHeight = 24, BorderBrush = Tokens.Brush("Border"), BorderThickness = new Thickness(0.5), Padding = new Thickness(8, 0, 8, 0),
                    Child = x < rows[y].Count ? Kit.Text(rows[y][x], 12, "TextStrong", y == 0 ? FontWeights.SemiBold : null).With(t => t.VerticalAlignment = VerticalAlignment.Center) : null,
                });
            }
            return line;
        });
        list.ItemsSource = Enumerable.Range(0, rows.Count).ToList();
        return new ScrollViewer
        {
            Content = list, HorizontalScrollMode = ScrollMode.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        }.Named(Texts.Doc_Table, "fd.files.table");
    }

    // Find in file

    /// <summary>What a result of the search asks for: its words in the field, the view at its line.</summary>
    private void Go(string text, int line)
    {
        if (model.State?.canFind != true || source is null || lines is null) return;
        if (text.Length == 0) { lines.ShowLine(line - 1); return; }
        bar.Shown(true);
        find.Text = text;
        // From the first match to the one on the line asked for.
        for (var step = 0; step < 1_000; step++)
        {
            var found = source.Find(text, 0);
            if (found.current is not { } at || found.matches[(int)at].line + 1 >= line || at + 1 >= found.matches.Count) break;
            source.Find(text, 1);
        }
        Search(0);
    }

    private void Find(bool on)
    {
        bar.Shown(on);
        if (on) { find.Focus(FocusState.Programmatic); find.SelectAll(); return; }
        find.Text = "";
        // The keyboard stays in the file.
        (lines as Control)?.Focus(FocusState.Programmatic);
    }

    private void Search(int step)
    {
        if (source is null || lines is null) return;
        var found = source.Find(find.Text, step);
        counter.Text = found.counter ?? "";
        counter.Foreground = Tokens.Brush(found.matches.Count == 0 ? "Removed" : "TextMuted");
        previous.IsEnabled = next.IsEnabled = found.matches.Count > 0;
        previous.Opacity = next.Opacity = found.matches.Count > 0 ? 1 : 0.4;
        lines.Mark(found);
    }

    private static string Plain(string text) => text.Replace("\r\n", "\n").Replace('\r', '\n');
}
