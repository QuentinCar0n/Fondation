using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Markdown;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using uniffi.fondation_client_core;

namespace Fondation.App.Documents;

/// <summary>
/// What a file holds, read only, from its bytes (DocumentPreviews.swift, FilePreviewExtras.swift): the panel Files gives
/// them. The core reads the formats, off the UI thread; here is only the drawing.
/// </summary>
internal static class DocumentPreview
{
    /// <summary>The view of a document of this kind; it shows a spinner while the file is read.</summary>
    public static FrameworkElement Of(DocumentPreviewKind kind, byte[] data, AppServices services) => kind switch
    {
        DocumentPreviewKind.Spreadsheet => Later(() => Rust.ReadSpreadsheet(data), s => Pages(kind, s.Count, Texts.Doc_PreviousSheet, Texts.Doc_NextSheet, i => Sheet(s[i]), (Texts.Doc_Sheet, i => s[i].name)), Texts.Doc_NoSheets),
        DocumentPreviewKind.Word => Later(() => Rust.ReadWord(data), p => Pages(kind, p.Count, Texts.Doc_PreviousPage, Texts.Doc_NextPage, i => Paper(p[i])), Texts.Doc_NoWord),
        DocumentPreviewKind.Slides => Later(() => Rust.ReadSlides(data), s => Pages(kind, s.Count, Texts.Doc_PreviousSlide, Texts.Doc_NextSlide, i => Slide(s[i], i)), Texts.Doc_NoSlides),
        DocumentPreviewKind.Epub => Later(() => Rust.ReadEpub(data), c => new EpubView(c, services), Texts.Doc_NoEpub),
        DocumentPreviewKind.Archive or DocumentPreviewKind.Tar => Later(() => ArchiveFile.Open(data, kind == DocumentPreviewKind.Tar), a => new ArchiveView(a), Texts.Doc_NoArchive),
        DocumentPreviewKind.Sqlite => Later(() => SqlitePreview.Open(data, Path.GetTempPath()), d => new SqliteView(d), Texts.Doc_NoTables),
        DocumentPreviewKind.Notebook => Later(() => Rust.ReadNotebook(data), c => new NotebookView(c, services), Texts.Doc_NoNotebook),
        DocumentPreviewKind.Font => new FontView(data),
        _ => Message(Texts.Doc_None),
    };

    /// <summary>A sentence in the middle.</summary>
    public static FrameworkElement Message(string text) =>
        Kit.Text(text, 13, "TextMuted", wrap: true).With(t => { t.HorizontalAlignment = HorizontalAlignment.Center; t.TextAlignment = TextAlignment.Center; }).Pad(24, 24, 24, 24);

    /// <summary>Reads off the UI thread. When it cannot, the reason of the core, else <paramref name="otherwise"/>.</summary>
    internal static Grid Later<T>(Func<T> read, Func<T, FrameworkElement> show, string otherwise)
    {
        var place = new Grid { Children = { new ProgressRing { Width = 24, Height = 24, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center } } };
        _ = ReadAsync();
        return place;
        async Task ReadAsync()
        {
            FrameworkElement view;
            try
            {
                var what = await Task.Run(read);
                view = what is System.Collections.ICollection { Count: 0 } ? Message(otherwise) : show(what);
            }
            catch (Exception e) when (e is DocumentException or ArchiveException) { view = Message(Words(e, otherwise)); }
            place.Children.Clear();
            place.Children.Add(view);
        }
    }

    /// <summary>Why the core refuses a file.</summary>
    private static string Words(Exception e, string otherwise) => e switch
    {
        ArchiveException.TooManyEntries => Texts.Doc_TooManyEntries,
        ArchiveException.UnsupportedTar => Texts.Doc_TarNumber,
        ArchiveException.Damaged => Texts.Doc_Damaged,
        ArchiveException.EntryTooLarge => Texts.Doc_EntryLimit,
        DocumentException.NoChapters => Texts.Doc_NoChapters,
        _ => otherwise,
    };

    /// <summary>The bar over a preview: 30 high, a line under it.</summary>
    internal static StackPanel Bar(params (string Width, UIElement? Child)[] cells) => Kit.Column(0, Kit.Line(2, cells).With(g => { g.Height = 30; g.Padding = new Thickness(10, 0, 10, 0); }), Kit.Rule("Divider"));

    internal static SoftButton Button(AppIcon icon, string words, Action run) => SoftButton.OfIcon(icon, words, run, 26, 13);

    /// <summary>One page at a time, with the buttons to go through them (DocPager).</summary>
    private static Grid Pages(DocumentPreviewKind kind, int count, string previous, string next, Func<int, FrameworkElement> page, (string Name, Func<int, string> Title)? pick = null)
    {
        var at = 0;
        var fits = true;
        var body = new ContentPresenter { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch };
        var counter = Kit.Text("", 11.5, "TextMuted", mono: true).With(t => t.MinWidth = 52);
        SoftButton back = null!, forward = null!;
        ComboBox? names = null;
        SoftButton? fit = null;
        void Show(int to)
        {
            at = Math.Clamp(to, 0, count - 1);
            counter.Text = Rust.DocumentCounter(kind, (uint)at, (uint)count);
            (back.IsEnabled, forward.IsEnabled) = (at > 0, at < count - 1);
            body.Content = page(at).With(p => p.MaxWidth = fits ? double.PositiveInfinity : 640);
            if (names is not null && names.SelectedIndex != at) names.SelectedIndex = at;
        }
        back = Button(AppIcon.Previous, previous, () => Show(at - 1));
        forward = Button(AppIcon.Next, next, () => Show(at + 1));
        if (pick is { } p)
        {
            names = new ComboBox { MinHeight = 0, Height = 24, FontSize = 12, Padding = new Thickness(8, 0, 0, 0) }.Named(p.Name);
            for (var i = 0; i < count; i++) names.Items.Add(p.Title(i));
            names.SelectionChanged += (_, _) => { if (names.SelectedIndex >= 0 && names.SelectedIndex != at) Show(names.SelectedIndex); };
        }
        else
        {
            fit = Button(AppIcon.FitWidth, Texts.Doc_FitWidth, () => { fits = !fits; fit!.Colors(fits ? "FgActive" : null, "FgHover").State(fits ? Texts.Markdown_Selected : ""); Show(at); });
            fit.Colors("FgActive", "FgHover").State(Texts.Markdown_Selected);
        }
        Show(0);
        return Kit.Stack(0, ("Auto", Bar(("Auto", back), ("Auto", counter), ("Auto", forward), ("*", new Grid()), ("Auto", names), ("Auto", fit))), ("*", body));
    }

    /// <summary>Rows of cells of one width; the rows are made near the screen.</summary>
    internal static ScrollViewer Table(IReadOnlyList<string>? head, IReadOnlyList<IReadOnlyList<string>> rows, double width, double size, bool mono, bool numbers, string name)
    {
        TextBlock Cell(string text, bool title) => Kit.Text(text, title ? 10.5 : size, title || text is "NULL" or "BLOB" ? "TextMuted" : "Text", title ? FontWeights.Medium : null, mono: mono && !title)
            .With(t => { t.IsTextSelectionEnabled = !title; if (title && numbers) t.HorizontalAlignment = HorizontalAlignment.Center; });
        Border Box(UIElement? text, double w) => new() { Width = w, Padding = new Thickness(4, 3, 4, 3), BorderBrush = Tokens.Brush("Divider"), BorderThickness = new Thickness(0, 0, 0.5, 0.5), Child = text };
        StackPanel Line(IReadOnlyList<string> cells, int number, bool title) =>
            Kit.Row(0, [numbers ? Box(title ? null : Cell(number.ToString(), true).With(t => t.FontFamily = Families.Mono), 36) : null, .. cells.Select(c => Box(Cell(c, title), width))]);
        var list = new ItemsRepeater { ItemsSource = Enumerable.Range(0, rows.Count).ToList(), ItemTemplate = new LineFactory(i => Line(rows[i], i + 1, false)), Layout = new StackLayout() };
        return new ScrollViewer { HorizontalScrollMode = ScrollMode.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, Content = Kit.Column(0, head is null ? null : Line(head, 0, true), list) }.Named(name);
    }

    private static FrameworkElement Sheet(SpreadsheetSheet s) => Kit.Stack(0,
        ("Auto", Kit.Text(Texts.Doc_SheetNote, 11, "TextMuted", wrap: true).Pad(10, 4, 10, 4)),
        ("*", s.rows.Count == 0 ? Message(Texts.Doc_SheetEmpty) : Table([.. Enumerable.Range(0, s.rows[0].Count).Select(i => Rust.SpreadsheetColumnName((uint)i))], s.rows, 110, 12, false, true, Texts.Doc_SheetNamed.Fill(("name", s.name)))),
        ("Auto", s.truncatedColumns ? Kit.Text(Texts.Doc_SheetMore, 11, "TextMuted").Pad(6, 6, 6, 6) : null));

    private static ScrollViewer Paper(List<DocumentParagraph> page) => new()
    {
        Content = new Border
        {
            CornerRadius = new CornerRadius(6), Background = Tokens.Brush("Pill", 0.35), Padding = new Thickness(28), Margin = new Thickness(12), Child = Kit.Column(8, [.. page.Select(p => Words(p.text, p.heading ? 17 : 13.5, p.heading))]),
        },
    };

    internal static TextBlock Words(string text, double size, bool heading) =>
        Kit.Text(text, size, "Text", heading ? FontWeights.SemiBold : null, wrap: true).With(t => { t.IsTextSelectionEnabled = true; if (heading) t.Heading(2); });

    private static ScrollViewer Slide(DocumentSlide s, int index)
    {
        var card = new Border { CornerRadius = new CornerRadius(6), Background = Tokens.Brush("Pill", 0.35), Padding = new Thickness(28), Margin = new Thickness(12), MinHeight = 240 }.Named(Texts.Doc_SlideNamed.Fill(("n", index + 1)));
        card.Child = Kit.Column(10, [s.hidden ? Kit.Row(5, Kit.Icon(AppIcon.EyeOff, 12, "TextMuted"), Kit.Text(Texts.Doc_HiddenSlide, 11.5, "TextMuted")) : null, s.title.Length == 0 ? null : Words(s.title, 20, true), .. s.lines.Select(l => Words(l, 14, false))]);
        // 16 by 9, and more when the words need it.
        card.SizeChanged += (_, e) => card.MinHeight = Math.Max(240, Math.Round(e.NewSize.Width * 9 / 16));
        return new ScrollViewer { Content = card };
    }
}

/// <summary>A view for each number of a list.</summary>
internal sealed partial class LineFactory(Func<int, UIElement> make) : IElementFactory
{
    private readonly Stack<ContentPresenter> free = [];

    public UIElement GetElement(ElementFactoryGetArgs args)
    {
        var place = free.TryPop(out var old) ? old : new ContentPresenter { HorizontalContentAlignment = HorizontalAlignment.Stretch };
        place.Content = make((int)args.Data);
        return place;
    }

    public void RecycleElement(ElementFactoryRecycleArgs args)
    {
        var place = (ContentPresenter)args.Element;
        place.Content = null;
        free.Push(place);
    }
}

/// <summary>A book, a chapter at a time, in the size the reader likes.</summary>
internal sealed partial class EpubView : UserControl
{
    private const double Usual = 15;

    public EpubView(List<EpubChapter> chapters, AppServices services)
    {
        IsTabStop = false;
        var (at, size) = (0, Usual);
        var body = new ScrollViewer();
        var counter = Kit.Text("", 11.5, "TextMuted", mono: true).With(t => t.MinWidth = 52);
        var names = new ComboBox { MaxWidth = 180, MinHeight = 0, Height = 24, FontSize = 12, Padding = new Thickness(8, 0, 0, 0) }.Named(Texts.Doc_Chapter);
        foreach (var c in chapters) names.Items.Add(c.title);
        var reader = services.Conversation.Reader;
        SoftButton back = null!, forward = null!;
        SoftButton? aloud = null;
        void Show(int to)
        {
            if (to != at && reader?.Current == chapters[at].spoken) reader.Stop();
            at = Math.Clamp(to, 0, chapters.Count - 1);
            counter.Text = Rust.DocumentCounter(DocumentPreviewKind.Epub, (uint)at, (uint)chapters.Count);
            (back.IsEnabled, forward.IsEnabled) = (at > 0, at < chapters.Count - 1);
            if (names.SelectedIndex != at) names.SelectedIndex = at;
            body.Content = Kit.Column(size * 0.7, [.. chapters[at].blocks.Select(b => DocumentPreview.Words(b.text, b.heading ? size * 1.35 : size, b.heading).With(t => t.FontFamily = Families.Serif))])
                .With(p => { p.MaxWidth = 680; p.Padding = new Thickness(24); });
            Say();
        }
        void Say()
        {
            if (aloud is null) return;
            var reading = reader?.Current == chapters[at].spoken;
            var words = reading ? Texts.Read_Stop : Texts.Message_ReadAloud;
            aloud.Tip(words).Named(words);
            ((RoleIcon)aloud.Content).Role = reading ? AppIcon.StopCircle : AppIcon.Speaker;
        }
        back = DocumentPreview.Button(AppIcon.Previous, Texts.Doc_PreviousChapter, () => Show(at - 1));
        forward = DocumentPreview.Button(AppIcon.Next, Texts.Doc_NextChapter, () => Show(at + 1));
        if (reader is not null) aloud = DocumentPreview.Button(AppIcon.Speaker, Texts.Message_ReadAloud, () => { if (reader.Current == chapters[at].spoken) reader.Stop(); else reader.Read(chapters[at].spoken); });
        names.SelectionChanged += (_, _) => { if (names.SelectedIndex >= 0 && names.SelectedIndex != at) Show(names.SelectedIndex); };
        void Size(double to) { size = Math.Clamp(to, 11, 28); Show(at); }
        Content = Kit.Stack(0, ("Auto", DocumentPreview.Bar(("Auto", back), ("Auto", counter), ("Auto", forward), ("*", new Grid()), ("Auto", names), ("Auto", aloud),
            ("Auto", DocumentPreview.Button(AppIcon.TextSmaller, Texts.Doc_Smaller, () => Size(size - 1))), ("Auto", DocumentPreview.Button(AppIcon.TextLarger, Texts.Doc_Larger, () => Size(size + 1))),
            ("Auto", DocumentPreview.Button(AppIcon.Reset, Texts.Doc_UsualSize, () => Size(Usual))))), ("*", body));
        if (reader is not null) this.While(() => { reader.Changed += Say; Say(); }, () => { reader.Changed -= Say; if (reader.Current == chapters[at].spoken) reader.Stop(); });
        Show(0);
    }
}

/// <summary>The files of an archive, folder by folder; a text or an image opens in place.</summary>
internal sealed partial class ArchiveView : UserControl
{
    private readonly ArchiveFile archive;
    private string folder = "";

    public ArchiveView(ArchiveFile archive)
    {
        this.archive = archive;
        IsTabStop = false;
        Show("");
    }

    private void Show(string path)
    {
        folder = path;
        var f = archive.Folder(path);
        static Grid Columns(UIElement name, UIElement? size, UIElement? date) => Kit.Line(8, ("*", name), ("80", size), ("140", date)).Pad(10, 0, 10, 0);
        static TextBlock Right(string text, double size, Windows.UI.Text.FontWeight? weight = null) => Kit.Text(text, size, "TextMuted", weight).With(t => t.HorizontalAlignment = HorizontalAlignment.Right);
        var rows = f.rows;
        var list = new ItemsRepeater
        {
            ItemsSource = Enumerable.Range(0, rows.Count).ToList(), Layout = new StackLayout(),
            ItemTemplate = new LineFactory(i => SoftButton.OfRow(Columns(Kit.Row(6, Kit.Icon(rows[i].isDir ? AppIcon.Folder : AppIcon.File, 13), Kit.Text(rows[i].name, 12, "Text")), Right(rows[i].size, 11.5), Right(When(rows[i].modified), 11.5)),
                () => { if (rows[i].isDir) Show(rows[i].path); else _ = OpenAsync(rows[i].path); }, 26, 4).Named(rows[i].name)),
        }.Named(Texts.Doc_Entries);
        Lay(f.title, f.parent, f.count, Kit.Stack(0, ("Auto", Columns(Kit.Text(Texts.Doc_Name, 11, "TextMuted", FontWeights.Medium), Right(Texts.Doc_Size, 11, FontWeights.Medium), Right(Texts.Doc_Modified, 11, FontWeights.Medium)).Pad(10, 4, 10, 4)),
            ("*", new ScrollViewer { Content = list })), () => Show(f.parent!));
    }

    private async Task OpenAsync(string path)
    {
        var from = folder;
        var content = await Task.Run(() => archive.OpenEntry(path));
        FrameworkElement view = content switch
        {
            ArchiveContent.Text t => new ScrollViewer { HorizontalScrollMode = ScrollMode.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, Content = new SelectableText(new TextLook(12) { Mono = true, Wrap = false, Leading = 0.21 }).Set(t.text).View.Pad(10, 10, 10, 10) },
            ArchiveContent.Image i when await Pictures.OfAsync(i.data) is { } picture => new ScrollViewer { Content = new Image { Source = picture.Source, Stretch = Stretch.Uniform, MaxWidth = picture.Size.Width, Margin = new Thickness(10) } },
            ArchiveContent.Message m => DocumentPreview.Message(m.text),
            _ => DocumentPreview.Message(Texts.Doc_NoPreview),
        };
        if (from == folder) Lay(path, from, "", view, () => Show(from));
    }

    private void Lay(string title, string? parent, string count, FrameworkElement body, Action up) => Content = Kit.Stack(0,
        ("Auto", DocumentPreview.Bar(("Auto", parent is null ? null : DocumentPreview.Button(AppIcon.Up, Texts.Doc_Parent, up)), ("*", Kit.Text(title, 12, "Text", FontWeights.Medium)), ("Auto", Kit.Text(count, 11.5, "TextMuted")))), ("*", body));

    private static string When(ArchiveDate? date)
    {
        DateTime? at = date switch
        {
            ArchiveDate.Local l when DateTime.TryParse(l.iso, System.Globalization.CultureInfo.InvariantCulture, out var t) => t,
            ArchiveDate.Instant i => DateTimeOffset.FromUnixTimeMilliseconds(i.unixMs).LocalDateTime,
            _ => null,
        };
        return at is { } d ? $"{d.ToString("d", System.Globalization.CultureInfo.CurrentCulture)} {d.ToString("t", System.Globalization.CultureInfo.CurrentCulture)}" : "";
    }
}

/// <summary>The tables of a database, 100 rows at a time.</summary>
internal sealed partial class SqliteView : UserControl
{
    public SqliteView(SqlitePreview database)
    {
        IsTabStop = false;
        var tables = database.Tables();
        if (tables.Count == 0) { Content = DocumentPreview.Message(Texts.Doc_NoTables); return; }
        SqlitePage page = null!;
        var names = new ComboBox { MinHeight = 0, Height = 24, FontSize = 12, Padding = new Thickness(8, 0, 0, 0), ItemsSource = tables }.Named(Texts.Doc_Table);
        TextBlock total = Kit.Text("", 11.5, "TextMuted"), range = Kit.Text("", 11.5, "TextMuted", mono: true);
        var body = new ContentPresenter { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch };
        SoftButton back = null!, forward = null!;
        async Task Show(ulong offset)
        {
            var table = tables[Math.Max(0, names.SelectedIndex)];
            page = await Task.Run(() => database.Page(table, offset));
            (total.Text, range.Text, back.IsEnabled, forward.IsEnabled) = (page.total, page.range, page.previous is not null, page.next is not null);
            body.Content = page.rows.Count == 0 ? DocumentPreview.Message(Texts.Doc_TableEmpty) : DocumentPreview.Table(page.columns, page.rows, 130, 12, true, false, Texts.Doc_TableNamed.Fill(("name", table)));
        }
        back = DocumentPreview.Button(AppIcon.Previous, Texts.Doc_PreviousPage, () => _ = Show(page.previous ?? 0));
        forward = DocumentPreview.Button(AppIcon.Next, Texts.Doc_NextPage, () => _ = Show(page.next ?? 0));
        names.SelectionChanged += (_, _) => _ = Show(0);
        Content = Kit.Stack(0, ("Auto", DocumentPreview.Bar(("Auto", names), ("*", total.Pad(8, 0, 0, 0)), ("Auto", back), ("Auto", range), ("Auto", forward))),
            ("Auto", Kit.Text(Texts.Doc_SqliteNote + (database.HasMoreTables() ? " " + Texts.Doc_SqliteLimit : ""), 11, "TextMuted", wrap: true).Pad(10, 4, 10, 4)), ("*", body));
        names.SelectedIndex = 0;
    }
}

/// <summary>The cells of a notebook with what they gave when it was saved, 40 at first.</summary>
internal sealed partial class NotebookView : UserControl
{
    private const int Step = 40;

    public NotebookView(List<NotebookCell> cells, AppServices services)
    {
        IsTabStop = false;
        var column = Kit.Column(12, Kit.Text(Texts.Doc_NotebookNote, 11.5, "TextMuted")).With(c => c.Padding = new Thickness(16));
        SoftButton more = null!;
        var shown = 0;
        void Show()
        {
            column.Children.Remove(more);
            for (var end = Math.Min(cells.Count, shown + Step); shown < end; shown++) column.Children.Add(Cell(cells[shown], shown + 1, services));
            if (shown == cells.Count) return;
            more = SoftButton.Ghost(Texts.Doc_MoreCells.Fill(("n", cells.Count - shown)), Show, size: 12.5);
            column.Children.Add(more);
        }
        Show();
        Content = new ScrollViewer { Content = column };
    }

    private static StackPanel Cell(NotebookCell cell, int number, AppServices services)
    {
        var stack = Kit.Column(6);
        if (cell.isMarkdown) stack.Children.Add(new MarkdownView(new MarkdownContext(services), 13.5).With(v => v.Set(cell.source)));
        else stack.Children.Add(new Border { CornerRadius = new CornerRadius(6), Background = Tokens.Brush("Pill", 0.5), Padding = new Thickness(10), Child = Mono(cell.source.Length == 0 ? " " : cell.source, 12, "Text") });
        foreach (var o in cell.outputs)
        {
            switch (o)
            {
                case NotebookOutput.Text t: stack.Children.Add(Mono(t.text, 11.5, "TextMuted").Named(Texts.Doc_Output.Fill(("n", number)))); break;
                case NotebookOutput.Html h: stack.Children.Add(Mono(h.source, 11.5, "TextMuted", 12).Named(Texts.Doc_HtmlOutput.Fill(("n", number)))); break;
                case NotebookOutput.Image i:
                    var image = new Image { MaxWidth = 520, Stretch = Stretch.Uniform, HorizontalAlignment = HorizontalAlignment.Left }.Named(Texts.Doc_Output.Fill(("n", number)));
                    image.Loaded += async (_, _) => { if (image.Source is null && await Pictures.OfAsync(i.png) is { } p) image.Source = p.Source; };
                    stack.Children.Add(image);
                    break;
            }
        }
        return stack;
    }

    private static RichTextBlock Mono(string text, double size, string brush, int lines = 0) => new SelectableText(new TextLook(size, brush) { Mono = true, Leading = 0.21, MaxLines = lines }).Set(text).View;
}

/// <summary>A sample of a font that is not installed: it is read from a file of ours.</summary>
internal sealed partial class FontView : UserControl
{
    private const string Fox = "The quick brown fox jumps over the lazy dog 0123456789", Letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ\nabcdefghijklmnopqrstuvwxyz\n!@#$%^&*()[]{}<>?/";

    public FontView(byte[] data)
    {
        IsTabStop = false;
        if (FontNames.FamilyOf(data) is not { } name) { Content = DocumentPreview.Message(Texts.Doc_None); return; }
        var file = Platform.WindowsFiles.Temporary("font", ".ttf");
        try { File.WriteAllBytes(file, data); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Content = DocumentPreview.Message(Texts.Doc_None); return; }
        var family = new FontFamily($"{new Uri(file).AbsoluteUri}#{name}");
        TextBlock Sample(string text, double size) => Kit.Text(text, size, "Text", wrap: true).With(t => t.FontFamily = family);
        Content = new ScrollViewer
        {
            Content = Kit.Column(14, [Kit.Text(name, 13, "TextMuted", FontWeights.Medium), .. new[] { 40.0, 28, 18, 13 }.Select(s => Sample(Fox, s)), Sample(Letters, 20)]).With(c => c.Padding = new Thickness(20)),
        }.Named(Texts.Doc_Font);
        Unloaded += (_, _) => { try { File.Delete(file); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } };
    }
}

/// <summary>The bytes of a file nothing else can show, 16 to a line.</summary>
internal sealed partial class HexView : UserControl
{
    private const int Line = 16, Step = 256;

    public HexView(byte[] data)
    {
        IsTabStop = false;
        if (data.Length == 0) { Content = DocumentPreview.Message(Texts.Doc_NoBytes); return; }
        var text = new SelectableText(new TextLook(12) { Mono = true, Wrap = false, Leading = 0.31 });
        var (lines, all) = (0, (data.Length + Line - 1) / Line);
        var more = SoftButton.Ghost(Texts.Doc_NextRows, size: 12.5);
        void Show()
        {
            lines = Math.Min(all, lines + Step);
            text.Set(string.Join('\n', Enumerable.Range(0, lines).Select(n => Row(data, n * Line))));
            more.Shown(lines < all);
        }
        more.Does(Show);
        Show();
        Content = new ScrollViewer { HorizontalScrollMode = ScrollMode.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, Content = Kit.Column(8, text.View, more).With(c => c.Padding = new Thickness(12)) }.Named(Texts.Doc_FileContents);
    }

    internal static string Row(byte[] data, int from)
    {
        var part = data.AsSpan(from, Math.Min(Line, data.Length - from)).ToArray();
        return $"{from:x8}  {string.Join(' ', part.Select(b => b.ToString("x2"))),-47}  {string.Concat(part.Select(b => b is >= 0x20 and <= 0x7E ? (char)b : '.'))}";
    }
}
