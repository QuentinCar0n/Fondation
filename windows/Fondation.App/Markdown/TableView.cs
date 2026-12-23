using System.Runtime.InteropServices.WindowsRuntime;
using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Media.Imaging;
using uniffi.fondation_client_core;
using Windows.ApplicationModel.DataTransfer;
using Windows.Foundation;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;
using TextRange = Microsoft.UI.Xaml.Documents.TextRange;

namespace Fondation.App.Markdown;

/// <summary>
/// A table (MarkdownTable.swift): the core says how wide each column is, a table that does not fit scrolls
/// sideways, and a button over it copies the whole in six forms.
/// </summary>
internal sealed partial class TableView : UserControl, IMarkdownBlock
{
    private const double PngWidth = 1600;
    private readonly MarkdownTable table;
    private readonly Border card;

    public TableView(MarkdownTable table, MarkdownContext context, double size)
    {
        this.table = table;
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Left;
        var grid = new TableGrid(table, context, size);
        card = new Border
        {
            BorderBrush = Tokens.Brush("Hairline"), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(8), Child = Blocks.Sideways(grid, ScrollBarVisibility.Auto),
            HorizontalAlignment = HorizontalAlignment.Left,
        };
        SizeChanged += (_, _) => grid.Available = ActualWidth - 2;
        var copy = SoftButton.OfIcon(AppIcon.Copy, Texts.Markdown_CopyTable, null, 24, 14, "TextMuted").With(b =>
        {
            b.Background = Glass.Brush();
            b.BorderBrush = Tokens.Brush("Hairline");
            b.BorderThickness = new Thickness(1);
            b.HorizontalAlignment = HorizontalAlignment.Right;
            b.VerticalAlignment = VerticalAlignment.Top;
            b.Margin = new Thickness(5);
            b.Opacity = 0;
            b.OpacityTransition = new ScalarTransition { Duration = TimeSpan.FromMilliseconds(120) };
        });
        copy.Does(() => ShowMenu(copy, context));
        PointerEntered += (_, _) => copy.Opacity = 1;
        PointerExited += (_, _) => copy.Opacity = copy.FocusState == FocusState.Unfocused ? 0 : 1;
        copy.GotFocus += (_, _) => copy.Opacity = 1;
        copy.LostFocus += (_, _) => copy.Opacity = 0;
        Content = new Grid { Children = { card, copy } };
        HorizontalAlignment = HorizontalAlignment.Stretch;
    }

    public bool Take(MarkdownBlock block) => block is MarkdownBlock.Table t && t.table.markdown == table.markdown;

    private void ShowMenu(SoftButton button, MarkdownContext context)
    {
        var menu = new MenuFlyout();
        void Add(string title, Func<Task<bool>> copy)
        {
            var item = new MenuFlyoutItem { Text = title };
            item.Click += async (_, _) => { if (await copy()) await Told(button); };
            menu.Items.Add(item);
        }
        string As(MarkdownTableFormat format) => Rust.MarkdownTableExport(table.markdown, format);
        void Plain(string title, MarkdownTableFormat format, bool html = false) => Add(title, () => Task.FromResult(html ? WithHtml(As(format), As(MarkdownTableFormat.Html)) : context.Services.Copy(As(format), "")));
        Plain(Texts.Markdown_CopyMarkdown, MarkdownTableFormat.Markdown);
        Plain(Texts.Markdown_CopyTsv, MarkdownTableFormat.Tsv);
        Plain(Texts.Markdown_CopyCsv, MarkdownTableFormat.Csv);
        Plain(Texts.Markdown_CopyHtml, MarkdownTableFormat.Html, true);
        Plain(Texts.Markdown_CopyChat, MarkdownTableFormat.Chat, true);
        Add(Texts.Markdown_CopyPng, () => CopyPicture(context));
        menu.ShowAt(button);
    }

    private static async Task Told(SoftButton button)
    {
        var glyph = (RoleIcon)button.Content;
        (glyph.Role, glyph.Foreground) = (AppIcon.Check, Tokens.Brush("DoneGreen"));
        button.Tip(Texts.Message_Copied).Named(Texts.Message_Copied);
        await Task.Delay(1200);
        (glyph.Role, glyph.Foreground) = (AppIcon.Copy, Tokens.Brush("TextMuted"));
        button.Tip(Texts.Markdown_CopyTable).Named(Texts.Markdown_CopyTable);
    }

    private static bool WithHtml(string text, string html)
    {
        var data = new DataPackage();
        data.SetText(text);
        data.SetHtmlFormat(HtmlFormatHelper.CreateHtmlFormat(html));
        return Put(data);
    }

    private static bool Put(DataPackage data)
    {
        try
        {
            Clipboard.SetContent(data);
            Clipboard.Flush();
            return true;
        }
        // Another program holds the clipboard.
        catch (System.Runtime.InteropServices.COMException) { return false; }
    }

    /// <summary>The table drawn alone, 1600 wide or its own width when it is smaller, on the color of the page.</summary>
    private async Task<bool> CopyPicture(MarkdownContext context)
    {
        try
        {
            var grid = new TableGrid(table, context, 14) { Available = Math.Max(card.ActualWidth, Math.Min(PngWidth / 2, 800)) };
            var page = new Border { Background = Tokens.Brush("Canvas"), Padding = new Thickness(1), Child = grid };
            // A picture is made of what is in the window: far outside of what it shows.
            var place = new Canvas { Width = 0, Height = 0, IsHitTestVisible = false, Children = { page } };
            Canvas.SetLeft(page, -20_000);
            var host = (Grid)Content;
            host.Children.Add(place);
            page.UpdateLayout();
            var target = new RenderTargetBitmap();
            await target.RenderAsync(page, (int)Math.Min(2 * page.ActualWidth, 4096), 0);
            host.Children.Remove(place);
            var pixels = (await target.GetPixelsAsync()).ToArray();
            var stream = new InMemoryRandomAccessStream();
            var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream);
            encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, (uint)target.PixelWidth, (uint)target.PixelHeight, 192, 192, pixels);
            await encoder.FlushAsync();
            var data = new DataPackage();
            data.SetBitmap(RandomAccessStreamReference.CreateFromStream(stream));
            return Put(data);
        }
        catch (Exception e) when (e is System.Runtime.InteropServices.COMException or ArgumentException)
        {
            context.Services.Log($"table not copied as a picture: {e.GetType().Name}");
            return false;
        }
    }
}

/// <summary>The cells of a table and the lines between them.</summary>
internal sealed partial class TableGrid : Panel
{
    private const double PadX = 10, PadY = 8;
    private readonly MarkdownTable table;
    private readonly List<TextBlock[]> rows = [];
    private readonly Border head = new() { Background = Tokens.Brush("Fg04") };
    private readonly List<Border> lines = [];
    private double[]? natural;
    private double[] widths = [], heights = [];

    public TableGrid(MarkdownTable table, MarkdownContext context, double size)
    {
        this.table = table;
        Children.Add(head);
        Add([.. table.columns.Select(c => c.header)], true);
        foreach (var row in table.rows) Add(row, false);
        for (var i = 0; i < rows.Count - 1; i++)
        {
            var line = new Border { Background = Tokens.Brush(i == 0 ? "Hairline" : "Divider") };
            lines.Add(line);
            Children.Add(line);
        }
        this.Named(string.Join("\n", table.rowLabels));

        void Add(IReadOnlyList<MarkdownText> cells, bool header)
        {
            var row = new TextBlock[table.columns.Count];
            for (var c = 0; c < row.Length; c++)
            {
                var column = table.columns[c];
                var text = Kit.Text("", size - 1, header ? "FgMuted" : "Text", header ? FontWeights.Medium : null, wrap: true).With(t =>
                {
                    t.LineHeight = Math.Round((size - 1) * (header ? 1.49 : 1.62), 1);
                    t.VerticalAlignment = VerticalAlignment.Top;
                    t.IsTextSelectionEnabled = true;
                    t.TextAlignment = column.align switch { TableAlign.Center => TextAlignment.Center, TableAlign.Trailing => TextAlignment.Right, _ => TextAlignment.Left };
                });
                if (column.numeric) text.Digits();
                Inlines(text, c < cells.Count ? cells[c] : new MarkdownText("", []), context, size - 1);
                Children.Add(row[c] = text);
            }
            rows.Add(row);
        }
    }

    /// <summary>The width the table may take.</summary>
    public double Available
    {
        get;
        set
        {
            if (Math.Abs(field - value) < 0.5 || value <= 0) return;
            field = value;
            InvalidateMeasure();
        }
    } = 600;

    /// <summary>The styles of a cell. A <see cref="TextBlock"/> costs less than what a paragraph needs.</summary>
    internal static void Inlines(TextBlock into, MarkdownText text, MarkdownContext context, double size, string codeFill = "Pill")
    {
        if (text.spans.Count == 0) { into.Text = text.text; return; }
        var code = new TextHighlighter { Background = Tokens.Brush(codeFill), Foreground = into.Foreground };
        var at = 0;
        foreach (var span in text.spans)
        {
            var (from, to) = ((int)span.start, (int)span.end);
            if (from > at) into.Inlines.Add(new Run { Text = text.text[at..from] });
            var run = new Run { Text = text.text[from..to] };
            if (span.bold) run.FontWeight = FontWeights.SemiBold;
            if (span.italic) run.FontStyle = Windows.UI.Text.FontStyle.Italic;
            if (span.strike) run.TextDecorations = Windows.UI.Text.TextDecorations.Strikethrough;
            if (span.code)
            {
                run.FontFamily = Families.Mono;
                run.FontSize = size - 1.5;
                code.Ranges.Add(new TextRange(from, to - from));
            }
            if (span.link is { } link)
            {
                var hyperlink = new Hyperlink { UnderlineStyle = UnderlineStyle.None, Foreground = Tokens.Brush("Link"), Inlines = { run } };
                hyperlink.Click += (_, _) => context.Open(link);
                into.Inlines.Add(hyperlink);
            }
            else into.Inlines.Add(run);
            at = to;
        }
        if (at < text.text.Length) into.Inlines.Add(new Run { Text = text.text[at..] });
        if (code.Ranges.Count > 0) into.TextHighlighters.Add(code);
    }

    protected override Size MeasureOverride(Size size)
    {
        var open = new Size(double.PositiveInfinity, double.PositiveInfinity);
        if (natural is null)
        {
            natural = new double[table.columns.Count];
            foreach (var row in rows)
            {
                for (var c = 0; c < row.Length; c++)
                {
                    row[c].Measure(open);
                    natural[c] = Math.Max(natural[c], Math.Ceiling(row[c].DesiredSize.Width));
                }
            }
        }
        widths = [.. Rust.MarkdownTableWidths([.. natural], [.. table.columns.Select(c => c.compressible)], Available).widths];
        heights = new double[rows.Count];
        for (var r = 0; r < rows.Count; r++)
        {
            for (var c = 0; c < widths.Length; c++)
            {
                rows[r][c].Measure(new Size(Math.Max(0, widths[c] - 2 * PadX), double.PositiveInfinity));
                heights[r] = Math.Max(heights[r], Math.Ceiling(rows[r][c].DesiredSize.Height + 2 * PadY));
            }
        }
        head.Measure(open);
        foreach (var line in lines) line.Measure(open);
        return new Size(widths.Sum(), heights.Sum());
    }

    protected override Size ArrangeOverride(Size size)
    {
        var y = 0.0;
        var full = Math.Max(size.Width, widths.Sum());
        for (var r = 0; r < rows.Count; r++)
        {
            var x = 0.0;
            for (var c = 0; c < widths.Length; c++)
            {
                rows[r][c].Arrange(new Rect(x + PadX, y + PadY, Math.Max(0, widths[c] - 2 * PadX), Math.Max(0, heights[r] - 2 * PadY)));
                x += widths[c];
            }
            if (r == 0) head.Arrange(new Rect(0, 0, full, heights[0]));
            y += heights[r];
            if (r < lines.Count) lines[r].Arrange(r == 0 ? new Rect(0, y - 1, full, 1) : new Rect(PadX, y - 1, Math.Max(0, full - 2 * PadX), 1));
        }
        return size;
    }
}
