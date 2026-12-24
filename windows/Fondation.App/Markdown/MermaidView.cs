using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;
using Windows.Foundation;
using Path = Microsoft.UI.Xaml.Shapes.Path;

namespace Fondation.App.Markdown;

/// <summary>A flowchart in Mermaid: the diagram, or its code. The core reads it and places it (MarkdownExtras.swift).</summary>
internal sealed partial class MermaidView : UserControl, IMarkdownBlock
{
    public const string Zoom = "mermaid";
    private readonly MarkdownContext context;
    private readonly double size;
    private readonly Border body = new();
    private readonly SoftButton toggle;
    private string source;
    private bool showsCode;

    public MermaidView(string source, MarkdownContext context, double size)
    {
        (this.source, this.context, this.size) = (source, context, size);
        IsTabStop = false;
        toggle = SoftButton.OfIcon(AppIcon.Code, Texts.Markdown_ShowCode, () => { showsCode = !showsCode; Show(); }, 24, 14, "TextMuted");
        var copy = SoftButton.OfIcon(AppIcon.Copy, Texts.Markdown_CopyCode, () => context.Services.Copy(this.source, ""), 24, 14, "TextMuted");
        var head = Kit.Line(4, ("*", Kit.Text("mermaid", 10.5, "TextDim", mono: true)), ("Auto", toggle), ("Auto", copy)).Pad(12, 5, 6, 0);
        Content = Kit.Box(Kit.Column(0, head, body), "CodeCard", "Fg", 8).With(b => b.BorderBrush = Tokens.Brush("Fg", 0.10));
        Show();
    }

    public bool Take(MarkdownBlock block)
    {
        if (block is not MarkdownBlock.Code { kind: MarkdownCodeKind.Mermaid } m) return false;
        if (m.code == source) return true;
        source = m.code;
        Show();
        return true;
    }

    private void Show()
    {
        var words = showsCode ? Texts.Markdown_ShowDiagram : Texts.Markdown_ShowCode;
        toggle.Tip(words).Named(words);
        ((RoleIcon)toggle.Content).Role = showsCode ? AppIcon.Workflow : AppIcon.Code;
        if (showsCode)
        {
            var code = new SelectableText(new TextLook(size - 1.5) { Mono = true, Leading = 0.21, Wrap = false }) { ItemId = context.ItemId }.Set(source);
            code.View.Margin = new Thickness(12, 8, 12, 8);
            body.Child = Blocks.Sideways(code.View, ScrollBarVisibility.Auto);
            return;
        }
        switch (Rust.MermaidDiagram(source))
        {
            case MermaidResult.Diagram d:
                var open = new SoftButton { Content = Draw(d.diagram), Padding = new Thickness(12), HoverFill = Tokens.Clear, HorizontalAlignment = HorizontalAlignment.Center }
                    .Tip(Texts.Markdown_ExpandDiagram).Named(Texts.Markdown_ExpandDiagram);
                open.Does(() => context.Services.Shell.Overlays.Show(Zoom, source));
                body.Child = Blocks.Sideways(open, ScrollBarVisibility.Auto);
                break;
            case MermaidResult.Failed f:
                body.Child = Kit.Row(8, Kit.Text(Texts.Markdown_NoDiagram.Fill(("reason", f.reason)), 12, "TextMuted", wrap: true), SoftButton.Action(Texts.Thread_Retry, Show, height: 24)).Pad(12, 8, 12, 12);
                break;
        }
    }

    /// <summary>The diagram as the core placed it.</summary>
    internal static Canvas Draw(MermaidDiagram d)
    {
        var canvas = new Canvas { Width = d.width, Height = d.height }.Named(Texts.Markdown_Diagram);
        foreach (var e in d.edges)
        {
            Point from = new(e.x1, e.y1), to = new(e.x2, e.y2);
            var figure = new PathFigure { StartPoint = from };
            Point before = from;
            if (e.curve is { } c)
            {
                figure.Segments.Add(new BezierSegment { Point1 = new(c.x1, c.y1), Point2 = new(c.x2, c.y2), Point3 = to });
                before = new(c.x2, c.y2);
            }
            else figure.Segments.Add(new LineSegment { Point = to });
            var line = new Path { Stroke = Tokens.Brush("Fg", 0.5), StrokeThickness = 1.3, Data = new PathGeometry { Figures = { figure } } };
            if (e.dashed) line.StrokeDashArray = [4 / 1.3, 3 / 1.3];
            canvas.Children.Add(line);
            if (e.arrow)
            {
                var angle = Math.Atan2(to.Y - before.Y, to.X - before.X);
                Point Side(double by) => new(to.X - 8 * Math.Cos(angle + by), to.Y - 8 * Math.Sin(angle + by));
                canvas.Children.Add(new Polygon { Fill = Tokens.Brush("Fg", 0.5), Points = [to, Side(0.4), Side(-0.4)] });
            }
            if (e.label is { Length: > 0 } words) Center(canvas, Kit.Box(Kit.Text(words, 10.5, "TextMuted"), "CodeCard", padding: new Thickness(3, 0, 3, 0), radius: 2), e.labelX, e.labelY);
        }
        foreach (var n in d.nodes)
        {
            Shape shape = n.shape switch
            {
                MermaidShape.Circle => new Ellipse(),
                MermaidShape.Diamond => new Polygon { Points = [new(n.width / 2, 0), new(n.width, n.height / 2), new(n.width / 2, n.height), new(0, n.height / 2)] },
                _ => new Rectangle { RadiusX = n.shape == MermaidShape.Round ? n.height / 2 : 4, RadiusY = n.shape == MermaidShape.Round ? n.height / 2 : 4 },
            };
            (shape.Width, shape.Height, shape.StrokeThickness) = (n.width, n.height, 1.2);
            (shape.Fill, shape.Stroke) = (Tokens.Brush("Bubble"), Tokens.Brush("Fg", 0.45));
            var label = Kit.Text(n.label, 11.5, "Text", wrap: true).With(t =>
            {
                (t.MaxLines, t.TextTrimming, t.TextAlignment, t.HorizontalAlignment) = (2, TextTrimming.CharacterEllipsis, TextAlignment.Center, HorizontalAlignment.Center);
            }).Pad(6, 0, 6, 0);
            var box = new Grid { Width = n.width, Height = n.height, Children = { shape, label } };
            Canvas.SetLeft(box, n.x);
            Canvas.SetTop(box, n.y);
            canvas.Children.Add(box);
        }
        return canvas;
    }

    private static void Center(Canvas canvas, FrameworkElement element, double x, double y)
    {
        element.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        Canvas.SetLeft(element, x - element.DesiredSize.Width / 2);
        Canvas.SetTop(element, y - element.DesiredSize.Height / 2);
        canvas.Children.Add(element);
    }
}

/// <summary>The diagram alone, larger or smaller.</summary>
internal sealed partial class MermaidSheet : UserControl
{
    public MermaidSheet(AppServices services, string source)
    {
        (MinWidth, MinHeight) = (640, 460);
        if (Rust.MermaidDiagram(source) is not MermaidResult.Diagram { diagram: var d }) return;
        var scale = 1.0;
        var view = new Viewbox { Child = MermaidView.Draw(d), Stretch = Stretch.Uniform, Margin = new Thickness(24) };
        void Zoom(double to)
        {
            scale = Math.Clamp(to, 0.25, 6);
            (view.Width, view.Height) = (d.width * scale, d.height * scale);
        }
        Zoom(1);
        SoftButton Button(AppIcon icon, string words, Action run) => SoftButton.OfIcon(icon, words, run);
        var close = Button(AppIcon.Close, Texts.Agents_Close, () => services.Shell.Overlays.Close(MermaidView.Zoom));
        // The keys come here: Escape closes.
        close.Loaded += (_, _) => close.Focus(FocusState.Programmatic);
        var bar = Kit.Line(4, ("*", Kit.Text(Texts.Markdown_Diagram, 13, "Fg", Microsoft.UI.Text.FontWeights.SemiBold).Heading(1)),
            ("Auto", Button(AppIcon.ZoomOut, Texts.Markdown_ZoomOut, () => Zoom(scale / 1.25))), ("Auto", Button(AppIcon.Reset, Texts.Markdown_ZoomReset, () => Zoom(1))),
            ("Auto", Button(AppIcon.ZoomIn, Texts.Markdown_ZoomIn, () => Zoom(scale * 1.25))), ("Auto", close));
        bar.Margin = new Thickness(12);
        Content = Kit.Stack(0, ("Auto", bar), ("Auto", Kit.Rule()), ("*", new ScrollViewer { HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollMode = ScrollMode.Auto, Content = view }))
            .With(g => { (g.Background, g.Width, g.Height) = (Tokens.Brush("Popover"), 860, 620); });
    }
}
