using Fondation.App.Controls;
using Fondation.App.Documents;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using uniffi.fondation_client_core;

namespace Fondation.App.Surfaces;

/// <summary>The lines of a text file with their numbers (sourceView). Only those on screen are made: the core keeps the text.</summary>
internal sealed partial class SourceView : GroupView
{
    private const double Line = 19;
    private readonly SourceText source;
    private readonly bool wrap;
    private readonly double gutter;
    private readonly int count;
    private readonly ItemsRepeater list;
    private Dictionary<uint, SourceMatch> matches = [];
    private uint? current;

    public SourceView(SourceText source, bool wrap)
    {
        (this.source, this.wrap) = (source, wrap);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        var info = source.Info();
        gutter = info.gutter;
        count = (int)info.lineCount;
        list = new ItemsRepeater { Layout = new StackLayout(), ItemTemplate = new LineFactory(Row), ItemsSource = Enumerable.Range(0, count).ToList(), Margin = new Thickness(0, 8, 12, 8) };
        var scroll = new ScrollViewer
        {
            Content = list, VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollMode = wrap ? ScrollMode.Disabled : ScrollMode.Auto, HorizontalScrollBarVisibility = wrap ? ScrollBarVisibility.Disabled : ScrollBarVisibility.Auto,
        }.Id("fd.files.lines");
        FrameworkElement? note = null;
        if (info.emptyNote is { } empty) note = Kit.Text(empty, 12, "TextMuted").With(t => t.Margin = new Thickness(12, 8, 12, 0));
        else if (info.clippedNote is not null || info.rowsNote is not null)
        {
            var words = Kit.Line(8, ("*", Kit.Text(info.clippedNote ?? "", 11.5, "TextMuted", wrap: true)), ("Auto", Kit.Text(info.rowsNote ?? "", 11.5, "TextMuted").Digits().Id("fd.files.rows")));
            words.Padding = new Thickness(12, 5, 12, 5);
            note = Kit.Stack(0, ("Auto", words), ("Auto", Kit.Rule("Border")));
        }
        Content = Kit.Stack(0, ("Auto", note), ("*", scroll));
        this.Named(Texts.Files_Contents, "fd.files.source");
    }

    private Grid Row(int at)
    {
        var text = source.Lines((uint)at, 1) is [var line] ? line : "";
        var number = new TextBlock { Text = (at + 1).ToString(), FontFamily = Families.Mono, FontSize = 12, Foreground = Tokens.Brush("TextDim"), HorizontalAlignment = HorizontalAlignment.Right };
        var words = new TextBlock
        {
            Text = text.Length == 0 ? " " : text, FontFamily = Families.Mono, FontSize = 12, Foreground = Tokens.Brush("Text"), IsTextSelectionEnabled = true, SelectionHighlightColor = Tokens.Brush("Selection"),
            TextWrapping = wrap ? TextWrapping.Wrap : TextWrapping.NoWrap,
        };
        if (matches.TryGetValue((uint)at, out var match))
        {
            var mark = new TextHighlighter { Background = Tokens.Brush("Working", 0.35), Foreground = Tokens.Brush("Text") };
            foreach (var r in match.ranges) mark.Ranges.Add(new((int)r.start, (int)(r.end - r.start)));
            words.TextHighlighters.Add(mark);
        }
        return Kit.Line(12, (gutter.ToString(System.Globalization.CultureInfo.InvariantCulture), number), (wrap ? "*" : "Auto", words)).With(g =>
        {
            g.MinHeight = Line;
            if (current == at) g.Background = Tokens.Brush("Working", 0.12);
        });
    }

    public void Mark(SourceFind found)
    {
        var before = matches.Keys.Append(current ?? uint.MaxValue).ToList();
        matches = found.matches.ToDictionary(m => m.line);
        var line = found.current is { } at ? found.matches[(int)at].line : (uint?)null;
        var moved = line is not null && line != current;
        current = line;
        // Only the lines that are made: the others are drawn when they come.
        foreach (var i in before.Concat(matches.Keys).Distinct().Where(i => i < count)) if (list.TryGetElement((int)i) is ContentPresenter place) place.Content = Row((int)i);
        if (moved) ShowLine((int)line!.Value);
    }

    /// <summary>The line in the middle of the view.</summary>
    public void ShowLine(int line)
    {
        if (count == 0) return;
        if (!IsLoaded)
        {
            RoutedEventHandler? once = null;
            once = (_, _) => { Loaded -= once; ShowLine(line); };
            Loaded += once;
            return;
        }
        line = Math.Clamp(line, 0, count - 1);
        DispatcherQueue.TryEnqueue(() =>
        {
            if (!IsLoaded) return;
            var place = list.GetOrCreateElement(line);
            list.UpdateLayout();
            place.StartBringIntoView(new BringIntoViewOptions { VerticalAlignmentRatio = 0.5, HorizontalAlignmentRatio = 0, AnimationDesired = !Motion.Reduced });
        });
    }
}
