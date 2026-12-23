using System.Collections.Specialized;
using System.ComponentModel;
using Fondation.App.Controls;
using Fondation.App.Palette;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.Shell;

/// <summary>The box the palette and the file dialogs share: 574 x 418, a search line, a list, a foot of keys.</summary>
internal static class PaletteFrame
{
    public static Border Box(string name, UIElement top, UIElement list, UIElement foot) => new Border
    {
        Width = 576, Height = 420, CornerRadius = new CornerRadius(16), Background = Tokens.Brush("Palette"), BorderBrush = Tokens.Brush("PaletteBorder"), BorderThickness = new Thickness(1),
        Child = Kit.Stack(0, ("48", new Border { Padding = new Thickness(8, 6, 8, 6), Child = top }), ("*", list),
            ("41", new Border { Background = Tokens.Brush("PaletteFooter"), BorderBrush = Tokens.Brush("PaletteFooterBorder"), BorderThickness = new Thickness(0, 1, 0, 0), Padding = new Thickness(16, 0, 16, 0), Child = foot })),
    }.With(b => Motion.Shadow(b, 48)).Named(name);

    /// <summary>A field without a frame of its own.</summary>
    public static TextBox Field(string placeholder, string name, string id)
    {
        var box = Fields.Text("", placeholder, double.NaN, height: 32, label: name).Id(id);
        box.Background = Tokens.Clear;
        box.BorderThickness = new Thickness(0);
        box.Padding = new Thickness(0, 6, 0, 0);
        // The states of the control bring their own brushes: this field stays clear.
        foreach (var key in new[] { "TextControlBackgroundPointerOver", "TextControlBackgroundFocused", "TextControlBorderBrushFocused" }) box.Resources[key] = Tokens.Clear;
        return box;
    }

    /// <summary>Keys and what they do: "Enter Select".</summary>
    public static StackPanel Keys(params (string[] Keys, string Text)?[] hints) => Kit.Row(12,
        [.. hints.OfType<(string[] Keys, string Text)>().Select(h => Kit.Row(4, new KeyCaps(h.Keys, "PaletteKbd", "FgMuted"), Kit.Text(h.Text, 13, "FgMuted")))]);

    public static readonly string[] Arrows = ["↑", "↓"];
}

/// <summary>The command palette (CommandPaletteView). <c>start</c>: a submenu to open at once.</summary>
public sealed partial class PaletteView : UserControl
{
    private readonly PaletteViewModel model;
    private readonly StackPanel list = new() { Padding = new Thickness(8, 8, 14, 8) };
    private readonly Dictionary<PaletteLine, SoftButton> rows = [];

    public PaletteView(AppServices services, string? start)
    {
        IsTabStop = false;
        void Close() => services.Shell.Overlays.Close(OverlayIds.Palette);
        model = new PaletteViewModel(services.Palette.Root, services.Palette.SearchAsync, Close);
        var field = PaletteFrame.Field(Texts.Palette_Search, Texts.Palette_SearchLabel, "fd.palette.search");
        var glass = Kit.Icon(AppIcon.Search).Pad(9, 0, 0, 0);
        var word = Kit.Text("", 12, "FgMuted", FontWeights.Medium);
        var chip = new SoftButton { MinHeight = 22, CornerRadius = new CornerRadius(6), Padding = new Thickness(6, 0, 6, 0), Content = Kit.Row(4, Kit.Icon(AppIcon.Previous, 11), word) }
            .Colors("Fg06", "Fg08").Does(() => model.Pop()).Tip(Texts.Palette_Back).Named(Texts.Palette_Back).Pad(8, 0, 0, 0);
        var scroller = new ScrollViewer { Content = list, HorizontalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden }.Id("fd.palette.list");
        var foot = new ContentPresenter { VerticalAlignment = VerticalAlignment.Center };
        Content = PaletteFrame.Box(Texts.Menu_CommandPalette, Kit.Line(7, ("Auto", new Grid { Children = { glass, chip } }), ("*", field)), scroller, foot);

        void Frame()
        {
            var sub = model.Submenu is not null;
            glass.Shown(!sub);
            chip.Shown(sub);
            word.Text = model.Submenu ?? "";
            field.PlaceholderText = sub ? Texts.Palette_SearchSub : Texts.Palette_Search;
            foot.Content = PaletteFrame.Keys((PaletteFrame.Arrows, Texts.Palette_Navigate), ([Texts.Palette_Enter], Texts.Palette_Select),
                sub ? ([Texts.Palette_Backspace], Texts.Palette_Back) : null, ([Texts.Palette_Esc], Texts.Palette_Close));
        }
        model.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(PaletteViewModel.Submenu)) Frame();
            if (e.PropertyName == nameof(PaletteViewModel.Query) && field.Text != model.Query) field.Text = model.Query;
            if (e.PropertyName is nameof(PaletteViewModel.ShowsNothingFound) or nameof(PaletteViewModel.Searching)) Draw();
        };
        model.Moved += line => rows.GetValueOrDefault(line)?.StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false });
        field.TextChanged += (_, _) => model.Query = field.Text;
        PreviewKeyDown += (_, e) =>
        {
            e.Handled = true;
            switch (e.Key)
            {
                case VirtualKey.Down: model.Move(1); break;
                case VirtualKey.Up: model.Move(-1); break;
                case VirtualKey.Enter: model.RunCurrent(); break;
                case VirtualKey.Escape: model.Escape(); break;
                case VirtualKey.Back when field.Text.Length == 0: e.Handled = model.Backspace(); break;
                default: e.Handled = false; break;
            }
        };
        Loaded += (_, _) => field.Focus(FocusState.Programmatic);
        var sub = start is null ? null : services.Palette.Submenu(start);
        model.Start(sub?.Title, sub?.Sections);
        Frame();
        Draw();
    }

    private void Draw()
    {
        list.Children.Clear();
        rows.Clear();
        if (model.ShowsNothingFound) list.Children.Add(Kit.Text(Texts.Palette_NoResults, 14, "FgMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Center).Pad(0, 24, 0, 24));
        foreach (var line in model.Lines)
        {
            if (line.Entry is not { } entry)
            {
                list.Children.Add(new Border { MinHeight = 28, Padding = new Thickness(8, 0, 8, 0), Child = Kit.Text(line.Label!, 12, "FgMuted", FontWeights.Medium).Heading(2) });
                continue;
            }
            var row = Row(line, entry);
            rows[line] = row;
            list.Children.Add(row);
        }
        if (model.Searching && model.Submenu is null)
        {
            list.Children.Add(Kit.Row(8, new ProgressRing { Width = 12, Height = 12, MinWidth = 0, MinHeight = 0 }, Kit.Text(Texts.Palette_SearchingMessages, 13, "FgMuted")).With(r => r.MinHeight = 32).Pad(8, 0, 0, 0));
        }
    }

    private SoftButton Row(PaletteLine line, PaletteEntry entry)
    {
        UIElement icon = entry.ProjectName is { } project ? new ProjectBadge { ProjectName = project, Size = 16 }
            : Kit.Icon(Enum.TryParse<AppIcon>(entry.Icon, out var role) ? role : AppIcon.Command, 15).With(i => i.Width = 16);
        var title = Kit.Text("", 14, "Fg");
        title.Inlines.Add(new Run { Text = entry.Bold is null ? entry.Title : entry.Title + " " });
        if (entry.Bold is { } bold) title.Inlines.Add(new Run { Text = bold, FontWeight = FontWeights.SemiBold });
        var row = SoftButton.OfRow(Kit.Line(8, ("Auto", icon), ("*", Kit.Column(1, title, entry.Description is null ? null : Kit.Text(entry.Description, 12, "FgMuted")).With(c => c.VerticalAlignment = VerticalAlignment.Center)),
            ("Auto", entry.Badge is null ? null : Kit.Text(entry.Badge, 12, "FgMuted").With(t => t.Opacity = 0.7)), ("Auto", entry.IsSubmenu ? Kit.Icon(AppIcon.Next, 10) : null),
            ("Auto", string.IsNullOrEmpty(entry.Shortcut) ? null : Kit.Text(entry.Shortcut, 12, "FgMuted", FontWeights.Medium))).With(g => g.Padding = new Thickness(8, 0, 8, 0)),
            () => model.Run(entry), entry.Description is null ? 32 : 46).Named(entry.Label, "fd.palette." + entry.Id);
        row.IsTabStop = false;
        row.HoverFill = Tokens.Clear;
        void Mark()
        {
            row.Background = line.Highlighted ? Tokens.Brush("RowHighlight") : Tokens.Clear;
            AutomationProperties.SetItemStatus(row, line.Highlighted ? "selected" : "");
        }
        line.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(PaletteLine.Highlighted)) Mark(); };
        // A row that comes under a pointer that rests is not a choice: only a move is.
        row.PointerMoved += (_, _) => { if (!line.Highlighted) model.Highlight(line); };
        Mark();
        return row;
    }
}

/// <summary>Go to file, and Search project contents (FilePickerView, ProjectSearchView).</summary>
public sealed partial class FileSearchView : UserControl
{
    private readonly FileSearch model;
    private readonly StackPanel list = new() { Padding = new Thickness(8, 8, 14, 8) };
    private readonly Dictionary<FileLine, SoftButton> rows = [];
    private readonly bool contents;

    public FileSearchView(AppServices services, bool contents, bool canGoBack)
    {
        this.contents = contents;
        IsTabStop = false;
        var overlay = contents ? OverlayIds.ProjectSearch : OverlayIds.FilePicker;
        void Close() => services.Shell.Overlays.Close(overlay);
        void Back() { Close(); services.Shell.Overlays.Show(OverlayIds.Palette); }
        var project = services.Shell.ActiveProject?.Id;
        void Open(string path, int line) => services.OpenProjectFile(path, line);
        model = contents ? new ContentSearchViewModel(services.Core, project, Open, Close) : new FilePickerViewModel(services.Core, project, Open, Close);
        var name = contents ? Texts.Contents_Search : Texts.Files_SearchLabel;
        var field = PaletteFrame.Field(contents ? Texts.Contents_Search : Texts.Files_Search, name, "fd.files.search");
        void Ask(int wait) => _ = model.RefreshAsync(TimeSpan.FromMilliseconds(wait));

        var options = Kit.Row(2);
        if (model is ContentSearchViewModel c)
        {
            void Option(string face, string tip, Func<bool> get, Action<bool> set, bool under = false, bool mono = false)
            {
                var b = new SoftButton { Width = 26, Height = 24, CornerRadius = new CornerRadius(6), Content = Kit.Text(face, 12, "FgMuted", mono: mono).With(t => { if (under) t.TextDecorations = Windows.UI.Text.TextDecorations.Underline; }) }.Tip(tip).Named(tip);
                void Paint() => b.Colors(get() ? "AccentToggle" : null, "Fg06").State(get() ? Texts.Contents_On : Texts.Contents_Off);
                b.Does(() => { set(!get()); Paint(); Ask(0); });
                Paint();
                options.Children.Add(b);
            }
            Option("Aa", Texts.Contents_MatchCase, () => c.MatchCase, v => c.MatchCase = v);
            Option("ab", Texts.Contents_WholeWord, () => c.WholeWord, v => c.WholeWord = v, under: true);
            Option(".*", Texts.Contents_Regex, () => c.Regex, v => c.Regex = v, mono: true);
        }

        var note = Kit.Text("", 12, "FgMuted").Pad(16, 0, 16, 0).Shown(false);
        var count = Kit.Text("", 12, "FgMuted").Id("fd.files.count");
        var back = canGoBack ? SoftButton.Ghost(Texts.Palette_Back, Back, size: 13, text: "FgMuted") : null;
        var foot = Kit.Line(12, ("Auto", PaletteFrame.Keys((PaletteFrame.Arrows, Texts.Palette_Navigate), ([Texts.Palette_Enter], Texts.Files_OpenFile))),
            ("Auto", canGoBack ? Kit.Row(4, new KeyCaps([Texts.Palette_Backspace], "PaletteKbd", "FgMuted"), back) : null), ("Auto", PaletteFrame.Keys(([Texts.Palette_Esc], Texts.Palette_Close))),
            ("*", count.With(t => t.HorizontalAlignment = HorizontalAlignment.Right)));
        var scroller = new ScrollViewer { Content = list, HorizontalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden };
        Content = PaletteFrame.Box(contents ? Texts.Contents_Search : Texts.Files_Picker,
            Kit.Line(7, ("Auto", Kit.Icon(contents ? AppIcon.Search : AppIcon.Files).Pad(9, 0, 0, 0)), ("*", field), ("Auto", contents ? options : null)), Kit.Stack(0, ("Auto", note), ("*", scroller)), foot);

        model.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(FileSearch.Note))
            {
                if (contents) count.Text = model.Note;
                else { note.Text = model.Note; note.Shown(model.Note.Length > 0); }
            }
            // The last thing an answer sets.
            if (e.PropertyName is nameof(FileSearch.IsError) or nameof(FileSearch.Message)) Draw();
        };
        model.Lines.CollectionChanged += (_, e) => { if (e.Action != NotifyCollectionChangedAction.Reset) return; Later(); };
        model.Moved += l => rows.GetValueOrDefault(l)?.StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false });
        field.TextChanged += (_, _) => { model.Query = field.Text; Ask(contents ? 180 : 0); };
        PreviewKeyDown += (_, e) =>
        {
            e.Handled = true;
            switch (e.Key)
            {
                case VirtualKey.Down: model.Move(1); break;
                case VirtualKey.Up: model.Move(-1); break;
                case VirtualKey.Enter: model.Open(); break;
                case VirtualKey.Escape: Close(); break;
                case VirtualKey.Back when field.Text.Length == 0 && canGoBack: Back(); break;
                default: e.Handled = false; break;
            }
        };
        Loaded += (_, _) => field.Focus(FocusState.Programmatic);
        Ask(0);
    }

    private bool drawing;

    /// <summary>Once, after all the lines of an answer are in the list.</summary>
    private void Later()
    {
        if (drawing) return;
        drawing = true;
        DispatcherQueue.TryEnqueue(() => { drawing = false; Draw(); });
    }

    private void Draw()
    {
        list.Children.Clear();
        rows.Clear();
        if (model.Message.Length > 0) list.Children.Add(Kit.Text(model.Message, 14, model.IsError ? "Removed" : "FgMuted", wrap: true).With(t => { t.HorizontalAlignment = HorizontalAlignment.Center; t.TextAlignment = TextAlignment.Center; }).Pad(0, 24, 0, 24).Id("fd.files.message"));
        foreach (var l in model.Lines)
        {
            if (l.IsHeader)
            {
                list.Children.Add(Kit.Text(l.Path, 12, "FgMuted", FontWeights.Medium).Pad(8, 6, 8, 2).Heading(2));
                continue;
            }
            var face = contents
                ? Kit.Line(8, ("34", Kit.Text(l.Line.ToString(), 11, "FgMuted", mono: true).With(t => t.HorizontalAlignment = HorizontalAlignment.Right)), ("*", Kit.Text(l.Text, 12, "Fg", mono: true)))
                : Kit.Line(8, ("Auto", VectorIcon.OfFile(l.Name)), ("Auto", Kit.Text(l.Name, 14, "Fg")), ("*", Kit.Text(l.Folder, 12, "FgMuted")));
            var row = SoftButton.OfRow(face.With(g => g.Padding = new Thickness(8, 0, 8, 0)), () => model.Open(l), contents ? 28 : 32).Named(l.Label);
            row.IsTabStop = false;
            row.HoverFill = Tokens.Clear;
            void Mark() { row.Background = l.Highlighted ? Tokens.Brush("RowHighlight") : Tokens.Clear; AutomationProperties.SetItemStatus(row, l.Highlighted ? "selected" : ""); }
            l.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(FileLine.Highlighted)) Mark(); };
            row.PointerMoved += (_, _) => { if (!l.Highlighted) model.Highlight(l); };
            Mark();
            rows[l] = row;
            list.Children.Add(row);
        }
    }
}
