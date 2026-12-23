using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.Markdown;

/// <summary>The view of each kind of block.</summary>
internal static class Blocks
{
    public static FrameworkElement Make(MarkdownBlock block, MarkdownContext c, double size) => block switch
    {
        MarkdownBlock.Paragraph p => new TextView(c, new TextLook(size)).With(v => v.Take(p)),
        MarkdownBlock.Heading h => new TextView(c, new TextLook(h.level switch { 1 => size + 4, 2 => size + 2, _ => size }) { Weight = FontWeights.SemiBold }, h.level)
            .With(v => v.Take(h)).Pad(0, 4, 0, 0),
        MarkdownBlock.Bullets or MarkdownBlock.Numbered => new ListBlock(c, size).With(v => v.Take(block)),
        MarkdownBlock.Quote q => Quote(q, c, size),
        MarkdownBlock.Math m => Formula(m, size),
        MarkdownBlock.Code { kind: MarkdownCodeKind.Mermaid } m => new MermaidView(m.code, c, size),
        MarkdownBlock.Code code => new CodeView(c, size, code.kind).With(v => v.Take(code)),
        MarkdownBlock.Table t => new TableView(t.table, c, size),
        MarkdownBlock.Template t => TemplateCard.Make(t.template, c),
        MarkdownBlock.Image i => new ImageBlock(i.url, i.alt, c),
        _ => new Grid(),
    };

    private static Grid Quote(MarkdownBlock.Quote q, MarkdownContext c, double size)
    {
        var text = new SelectableText(new TextLook(size), c.Open) { ItemId = c.ItemId, Mark = q.nested ? ">> " : "> " }.Set(q.text);
        text.View.Opacity = 0.85;
        LinkMenus.Follow(text, c);
        static Border Bar(double opacity) => new() { Width = 3, CornerRadius = new CornerRadius(1), Background = Tokens.Brush("Fg", opacity) };
        return Kit.Line(10, ("Auto", q.nested ? Bar(0.18) : null), ("Auto", Bar(0.25)), ("*", text.View)).Named(q.nested ? Texts.Markdown_NestedQuote : Texts.Markdown_Quote);
    }

    private static ScrollViewer Formula(MarkdownBlock.Math m, double size) => Sideways(Kit.Text(m.shown, size).With(t =>
    {
        t.FontFamily = Families.Serif;
        t.FontStyle = Windows.UI.Text.FontStyle.Italic;
        t.TextTrimming = TextTrimming.None;
        t.IsTextSelectionEnabled = true;
        t.HorizontalAlignment = HorizontalAlignment.Center;
    }).Pad(0, 4, 0, 4).Named(Texts.Markdown_Math.Fill(("tex", m.source))), ScrollBarVisibility.Hidden);

    /// <summary>What is wider than the column scrolls on its own; the wheel still moves the conversation.</summary>
    public static ScrollViewer Sideways(UIElement content, ScrollBarVisibility bar) => new()
    {
        HorizontalScrollBarVisibility = bar, HorizontalScrollMode = ScrollMode.Auto, VerticalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
        HorizontalContentAlignment = HorizontalAlignment.Stretch, Content = content, IsTabStop = false,
    };
}

/// <summary>A paragraph or a title.</summary>
internal sealed partial class TextView : UserControl, IMarkdownBlock
{
    private readonly SelectableText text;
    private readonly uint level;

    public TextView(MarkdownContext c, TextLook look, uint level = 0)
    {
        this.level = level;
        IsTabStop = false;
        text = new SelectableText(look, c.Open) { ItemId = c.ItemId, Mark = level == 0 ? "" : new string('#', (int)level) + " " };
        LinkMenus.Follow(text, c);
        Content = text.View;
        if (level > 0) text.View.Heading((int)Math.Min(9, level));
    }

    public bool Take(MarkdownBlock block)
    {
        switch (block)
        {
            case MarkdownBlock.Paragraph p when level == 0: text.Set(p.text); return true;
            case MarkdownBlock.Heading h when h.level == level: text.Set(h.text); return true;
            default: return false;
        }
    }
}

/// <summary>A list: its marks in their own column, 6 between the lines.</summary>
internal sealed partial class ListBlock : UserControl, IMarkdownBlock
{
    private readonly record struct Line(string Mark, string Name, double Inset, double Gap, bool? Done, bool Bullet);

    private readonly MarkdownContext context;
    private readonly double size;
    private readonly StackPanel rows = new() { Spacing = 6 };
    private readonly List<(Line Line, SelectableText Text)> lines = [];

    public ListBlock(MarkdownContext context, double size)
    {
        (this.context, this.size) = (context, size);
        IsTabStop = false;
        Content = rows;
    }

    public bool Take(MarkdownBlock block)
    {
        switch (block)
        {
            case MarkdownBlock.Bullets b:
                Set(b.items.ConvertAll(i => (i.nested ? new Line("◦", Texts.Markdown_NestedBullet, 28, 10, i.@checked, true) : new Line("•", Texts.Markdown_Bullet, 6, 10, i.@checked, true), i.text)));
                return true;
            case MarkdownBlock.Numbered n:
                Set(n.items.ConvertAll(i => (i.bullet
                    ? new Line("◦", Texts.Markdown_NestedBullet, 40, 8, null, true)
                    : new Line($"{i.number}.", (i.nested ? Texts.Markdown_NestedItem : Texts.Markdown_Item).Fill(("n", i.number)), i.nested ? 40 : 18, 8, null, false), i.text)));
                return true;
            default: return false;
        }
    }

    private void Set(List<(Line Line, MarkdownText Text)> next)
    {
        for (var i = 0; i < next.Count; i++)
        {
            var (line, words) = next[i];
            if (i < lines.Count && lines[i].Line == line) { lines[i].Text.Set(words); continue; }
            var text = new SelectableText(new TextLook(size, line.Done == true ? "TextMuted" : "Text") { Struck = line.Done == true }, context.Open)
            {
                ItemId = context.ItemId, Before = i == 0 ? "\n\n" : "\n", Mark = (line.Inset > 20 ? "  " : "") + (line.Bullet ? "-" : line.Mark) + " ",
            }.Set(words);
            LinkMenus.Follow(text, context);
            var row = Kit.Line(line.Gap, ("Auto", Mark(line)), ("*", text.View)).Pad(line.Inset, 0, 0, 0);
            if (i < lines.Count) (lines[i], rows.Children[i]) = ((line, text), row);
            else
            {
                lines.Add((line, text));
                rows.Children.Add(row);
            }
        }
        while (lines.Count > next.Count)
        {
            lines.RemoveAt(lines.Count - 1);
            rows.Children.RemoveAt(rows.Children.Count - 1);
        }
    }

    private FrameworkElement Mark(Line line)
    {
        if (line.Done is { } done) return new TaskBox(done, size - 1);
        var mark = Kit.Text(line.Mark, size, "Text", line.Bullet ? FontWeights.Bold : null).Digits().Named(line.Name);
        mark.VerticalAlignment = VerticalAlignment.Top;
        mark.LineHeight = Math.Round(size * 1.62, 1);
        mark.TextTrimming = TextTrimming.None;
        if (line.Bullet) mark.Width = 8;
        return mark;
    }
}

/// <summary>The box of a task: a click changes what is shown here, and nothing else.</summary>
internal sealed partial class TaskBox : UserControl
{
    public TaskBox(bool done, double size)
    {
        IsTabStop = false;
        VerticalAlignment = VerticalAlignment.Top;
        var icon = Kit.Icon(AppIcon.TaskOpen, size);
        var box = new SoftButton { Content = icon, HoverFill = Tokens.Clear, Width = 16, MinHeight = Math.Round(size * 1.7), Padding = new Thickness(0) }.Named(Texts.Markdown_ToggleTask);
        void Show()
        {
            icon.Role = done ? AppIcon.TaskDone : AppIcon.TaskOpen;
            icon.IconVariant = done ? FluentIcons.Common.IconVariant.Filled : FluentIcons.Common.IconVariant.Regular;
            icon.Foreground = Tokens.Brush(done ? "DoneGreen" : "TextMuted");
            box.State(done ? Texts.Markdown_Checked : Texts.Markdown_Unchecked);
        }
        box.Does(() => { done = !done; Show(); });
        Show();
        Content = box;
    }
}
