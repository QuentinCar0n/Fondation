using System.Runtime.CompilerServices;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using uniffi.fondation_client_core;
using Windows.Foundation;
using Windows.UI.Text;
using TextRange = Microsoft.UI.Xaml.Documents.TextRange;

namespace Fondation.App.Markdown;

/// <summary>How a <see cref="SelectableText"/> looks.</summary>
internal sealed record TextLook(double Size, string Brush = "Text")
{
    public FontWeight Weight { get; init; } = FontWeights.Normal;

    /// <summary>The space between two lines, as a part of the size (0.43 on the Mac).</summary>
    public double Leading { get; init; } = 0.43;

    /// <summary>A task that is done.</summary>
    public bool Struck { get; init; }
    public bool Mono { get; init; }
    public string CodeFill { get; init; } = "CodeBg";
    public bool Wrap { get; init; } = true;
    public TextAlignment Align { get; init; } = TextAlignment.Left;
    public int MaxLines { get; init; }
}

/// <summary>
/// One paragraph of a message, that can be selected: a <see cref="RichTextBlock"/> with the styles of the core's
/// <see cref="MarkdownText"/>. Its characters are counted as in <see cref="Text"/>, so a selection that runs
/// over several of them (<see cref="SelectionHub"/>) can cut each one.
/// </summary>
internal sealed class SelectableText
{
    private static readonly ConditionalWeakTable<RichTextBlock, SelectableText> All = [];
    private readonly List<(int From, Run Run)> runs = [];
    private readonly List<(int From, int To, MarkdownLink Link)> links = [];
    private readonly TextHighlighter code = new(), marked = new();
    private readonly Paragraph paragraph = new();
    private readonly TextLook look;

    public SelectableText(TextLook look, Action<MarkdownLink>? open = null)
    {
        this.look = look;
        Open = open;
        View = new RichTextBlock
        {
            FontSize = look.Size, FontWeight = look.Weight, Foreground = Tokens.Brush(look.Brush), IsTextSelectionEnabled = true,
            TextWrapping = look.Wrap ? TextWrapping.Wrap : TextWrapping.NoWrap, TextAlignment = look.Align, LineHeight = Math.Round(look.Size * (1.19 + look.Leading), 1),
            SelectionHighlightColor = Tokens.Brush("Selection"), ContextFlyout = null, SelectionFlyout = null, MaxLines = look.MaxLines,
            TextTrimming = look.MaxLines > 0 ? TextTrimming.CharacterEllipsis : TextTrimming.None,
        };
        if (look.Mono) View.FontFamily = Families.Mono;
        View.Blocks.Add(paragraph);
        code.Background = Tokens.Brush(look.CodeFill);
        code.Foreground = Tokens.Brush(look.Brush);
        marked.Background = Tokens.Brush("Selection");
        marked.Foreground = View.Foreground;
        View.TextHighlighters.Add(code);
        All.Add(View, this);
    }

    public RichTextBlock View { get; }
    public string Text { get; private set; } = "";
    public Action<MarkdownLink>? Open { get; }

    /// <summary>What a copy puts between the block before and this one.</summary>
    public string Before { get; init; } = "\n\n";

    /// <summary>What a copy writes in front of this block: "- ", "1. ".</summary>
    public string Mark { get; init; } = "";

    /// <summary>The message it belongs to.</summary>
    public string? ItemId { get; init; }

    public static SelectableText? Of(object? view) => view is RichTextBlock b && All.TryGetValue(b, out var text) ? text : null;

    public SelectableText Set(string text) => Set(new MarkdownText(text.Replace("\r\n", "\n"), []));

    public SelectableText Set(MarkdownText text)
    {
        Text = text.text;
        // Without the end of the paragraph the control adds.
        AutomationProperties.SetName(View, Text);
        if (runs.Count == 1 && links.Count == 0 && code.Ranges.Count == 0 && text.spans.Count == 0)
        {
            // A plain text that grows: the same run.
            runs[0].Run.Text = Text;
            return this;
        }
        paragraph.Inlines.Clear();
        runs.Clear();
        links.Clear();
        code.Ranges.Clear();
        var at = 0;
        foreach (var span in text.spans)
        {
            var (from, to) = ((int)span.start, (int)span.end);
            if (from > at) paragraph.Inlines.Add(Piece(at, from, null));
            paragraph.Inlines.Add(Piece(from, to, span));
            at = to;
        }
        if (at < Text.Length || runs.Count == 0) paragraph.Inlines.Add(Piece(at, Text.Length, null));
        return this;
    }

    private Inline Piece(int from, int to, MarkdownSpan? span)
    {
        var run = new Run { Text = Text[from..to] };
        runs.Add((from, run));
        if (look.Struck || span?.strike == true) run.TextDecorations = TextDecorations.Strikethrough;
        if (span is null) return run;
        if (span.bold) run.FontWeight = FontWeights.SemiBold;
        if (span.italic) run.FontStyle = FontStyle.Italic;
        if (span.code)
        {
            run.FontFamily = Families.Mono;
            run.FontSize = look.Size - 1.5;
            code.Ranges.Add(new TextRange(from, to - from));
        }
        if (span.link is not { } link) return run;
        links.Add((from, to, link));
        var hyperlink = new Hyperlink { UnderlineStyle = UnderlineStyle.None, Foreground = Tokens.Brush("Link"), Inlines = { run } };
        hyperlink.Click += (_, _) => Open?.Invoke(link);
        return hyperlink;
    }

    /// <summary>The character under a point of <see cref="View"/>.</summary>
    public int IndexAt(Point at)
    {
        if (at.Y < 0) return 0;
        if (at.Y > View.ActualHeight) return Text.Length;
        return IndexOf(View.GetPositionFromPoint(at));
    }

    private int IndexOf(TextPointer? pointer)
    {
        if (pointer is null) return 0;
        var offset = pointer.Offset;
        for (var i = runs.Count - 1; i >= 0; i--)
        {
            var (from, run) = runs[i];
            var start = run.ContentStart.Offset;
            if (offset >= start) return Math.Min(from + Math.Min(offset - start, run.Text.Length), Text.Length);
        }
        return 0;
    }

    private TextPointer? PointerAt(int index)
    {
        for (var i = runs.Count - 1; i >= 0; i--)
        {
            if (index >= runs[i].From) return runs[i].Run.ContentStart.GetPositionAtOffset(index - runs[i].From, LogicalDirection.Forward);
        }
        return View.ContentStart;
    }

    private MarkdownLink? LinkOf(int index)
    {
        foreach (var (from, to, link) in links) if (index >= from && index <= to) return link;
        return null;
    }

    /// <summary>The link under a point, for its menu.</summary>
    public MarkdownLink? LinkAt(Point at) => LinkOf(IndexAt(at));

    /// <summary>The link the selection starts in, for the menu key of the keyboard.</summary>
    public MarkdownLink? LinkOfSelection() => View.SelectionStart is { } start ? LinkOf(IndexOf(start)) : null;

    /// <summary>Selects as the control does it.</summary>
    public void Select(int from, int to)
    {
        if (PointerAt(Math.Min(from, to)) is { } a && PointerAt(Math.Max(from, to)) is { } b) View.Select(a, b);
    }

    public void Unselect()
    {
        if (View.SelectedText.Length > 0 && View.SelectionStart is { } start) View.Select(start, start);
    }

    /// <summary>Marks a part as selected, for a selection that began in another block; nothing when it is empty.</summary>
    public void Paint(int from, int to)
    {
        marked.Ranges.Clear();
        var shown = View.TextHighlighters.Contains(marked);
        if (to > from)
        {
            marked.Ranges.Add(new TextRange(from, to - from));
            if (!shown) View.TextHighlighters.Add(marked);
        }
        else if (shown) View.TextHighlighters.Remove(marked);
    }
}
