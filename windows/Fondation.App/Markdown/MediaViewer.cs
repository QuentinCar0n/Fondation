using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Platform;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;
using Windows.Foundation;
using Windows.System;

namespace Fondation.App.Markdown;

/// <summary>The images of a message, one at a time, with a pencil (ExpandedMediaView.swift).</summary>
internal sealed partial class MediaViewer : UserControl
{
    public const string Id = "media";
    internal sealed record Ask(IReadOnlyList<(string Url, string Alt)> Images, int At, string? ThreadId);

    private static readonly (AnnotationTool Tool, AppIcon Icon, string Title, string Tip, VirtualKey Key)[] Tools =
    [
        (AnnotationTool.Draw, AppIcon.Pencil, Texts.Media_Draw, Texts.Media_DrawTip, VirtualKey.D), (AnnotationTool.Arrow, AppIcon.UpRight, Texts.Media_Arrow, Texts.Media_ArrowTip, VirtualKey.A),
        (AnnotationTool.Text, AppIcon.Text, Texts.Media_Text, Texts.Media_TextTip, VirtualKey.T), (AnnotationTool.Erase, AppIcon.Eraser, Texts.Media_Erase, Texts.Media_EraseTip, VirtualKey.E),
    ];

    private static readonly (AnnotationColor Color, string Name, uint Rgb)[] Inks =
    [
        (AnnotationColor.Red, Texts.Media_Red, 0xF04545), (AnnotationColor.Orange, Texts.Media_Orange, 0xFA9121), (AnnotationColor.Green, Texts.Media_Green, 0x21C45E),
        (AnnotationColor.Black, Texts.Media_Black, 0x000000), (AnnotationColor.White, Texts.Media_White, 0xFFFFFF),
    ];

    private readonly AppServices services;
    private readonly Ask ask;
    private readonly TextBlock title = Kit.Text("", 13, "Fg", FontWeights.SemiBold), place = Kit.Text("", 12, "FgMuted");
    private readonly SoftButton previous, next, pencil, add, undo;
    private readonly Grid stage = new() { Padding = new Thickness(16) }, sheet = new() { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    private readonly Canvas ink = new() { Background = Tokens.Clear };
    private readonly Border bar = new();
    private readonly List<AnnotationStroke> strokes = [];
    private AnnotationStroke? current;
    private AnnotationTool tool = AnnotationTool.Draw;
    private AnnotationColor color = AnnotationColor.Red;
    private (TextBox Box, AnnotationPoint At)? writing;
    private ImageSource? picture;
    private Size size;
    private MediaFile? file;
    private string? annotated;
    private int index;
    private bool drawing;

    public static void Open(AppServices services, IReadOnlyList<(string Url, string Alt)> images, int at, string? threadId) => services.Shell.Overlays.Show(Id, new Ask(images, at, threadId));

    public MediaViewer(AppServices services, Ask ask)
    {
        (this.services, this.ask, index) = (services, ask, ask.At);
        (Width, Height) = (960, 720);
        IsTabStop = true;
        UseSystemFocusVisuals = false;
        SoftButton Button(AppIcon icon, string words, Action run) => SoftButton.OfIcon(icon, words, run, 26, 15);
        previous = Button(AppIcon.Previous, Texts.Media_Previous, () => Go(-1));
        next = Button(AppIcon.Next, Texts.Media_Next, () => Go(1));
        pencil = Button(AppIcon.Pencil, Texts.Media_DrawOn, () => Draw(true));
        add = Button(AppIcon.AddChat, Texts.Media_AddToChat, () => _ = AddAsync());
        undo = SoftButton.Ghost(Texts.Media_Undo, Undo);
        var head = Kit.Line(10, ("Auto", title.With(t => t.MaxWidth = 520)), ("*", place), ("Auto", previous), ("Auto", next), ("Auto", pencil), ("Auto", add),
            ("Auto", Button(AppIcon.Close, Texts.Media_Close, Close))).Pad(14, 10, 14, 10);
        stage.Background = Tokens.Fixed(0x000000);
        stage.Children.Add(sheet);
        AutomationProperties.SetName(stage, Texts.Media_Stage);
        stage.SizeChanged += (_, _) => Fit();
        Content = Kit.Stack(0, ("Auto", head), ("Auto", Kit.Rule()), ("*", stage), ("Auto", bar)).With(g => g.Background = Tokens.Brush("Popover"));
        ink.PointerPressed += Pressed;
        ink.PointerMoved += Moved;
        ink.PointerReleased += Released;
        PreviewKeyDown += Key;
        Loaded += (_, _) => { Focus(FocusState.Programmatic); _ = ShowAsync(); };
    }

    private void Close() => services.Shell.Overlays.Close(Id);

    private void Go(int by)
    {
        if (drawing || index + by < 0 || index + by >= ask.Images.Count) return;
        index += by;
        _ = ShowAsync();
    }

    private async Task ShowAsync()
    {
        var (url, alt) = ask.Images[index];
        var many = ask.Images.Count > 1;
        (picture, file, annotated) = (null, null, null);
        strokes.Clear();
        title.Text = alt.Length > 0 ? alt : Rust.MarkdownMediaSource(url)?.fileName is { Length: > 0 } name ? name : Texts.Media_Preview;
        place.Text = many ? Texts.Media_Place.Fill(("n", index + 1), ("total", ask.Images.Count)) : "";
        previous.Shown(many);
        next.Shown(many);
        var media = services.Conversation.Media;
        // What the message shows already, then the whole image.
        if (media.Known(url, ask.ThreadId, (uint)(2 * ImageTile.Most)) is { Data: { } small } && await Pictures.OfAsync(small) is { } thumb) Put(thumb.Source, thumb.Size);
        else Say(new ProgressRing { Width = 28, Height = 28 }.Named(Texts.Media_Loading));
        Buttons();
        var at = index;
        var got = await media.LoadAsync(url, ask.ThreadId);
        if (at != index) return;
        if (got.Data is { } data && await Pictures.OfAsync(data) is { } full)
        {
            file = got;
            Put(full.Source, full.Size);
        }
        else if (picture is null) Say(Kit.Text(Texts.Media_Failed, 13, "FgMuted"));
        Buttons();
    }

    private void Say(FrameworkElement what)
    {
        sheet.Children.Clear();
        (sheet.Width, sheet.Height) = (double.NaN, double.NaN);
        sheet.Children.Add(what);
    }

    private void Put(ImageSource source, Size natural)
    {
        (picture, size) = (source, natural);
        sheet.Children.Clear();
        sheet.Children.Add(new Image { Source = source, Stretch = Stretch.Fill });
        sheet.Children.Add(ink);
        Fit();
    }

    private void Fit()
    {
        if (picture is null || stage.ActualWidth < 40) return;
        var scale = Math.Min((stage.ActualWidth - 32) / size.Width, (stage.ActualHeight - 32) / size.Height);
        (sheet.Width, sheet.Height) = (Math.Max(1, size.Width * scale), Math.Max(1, size.Height * scale));
        Paint();
    }

    private void Buttons()
    {
        previous.IsEnabled = index > 0 && !drawing;
        next.IsEnabled = index < ask.Images.Count - 1 && !drawing;
        pencil.IsEnabled = picture is not null && !drawing;
        add.IsEnabled = picture is not null && !drawing && services.Conversation.Composer is not null;
        undo.IsEnabled = strokes.Count > 0;
    }

    // Drawing

    private void Draw(bool on)
    {
        drawing = on;
        if (!on) { strokes.Clear(); current = null; StopWriting(false); }
        ink.IsHitTestVisible = on;
        bar.Child = on ? Bar() : null;
        Paint();
        Buttons();
        Focus(FocusState.Programmatic);
    }

    private FrameworkElement Bar()
    {
        var tools = Kit.Row(2, [.. Tools.Select(t => new SoftButton
        {
            Padding = new Thickness(8, 4, 8, 4), Content = Kit.Row(5, Kit.Icon(t.Icon, 13, "Fg"), Kit.Text(t.Title, 12, "Fg")),
        }.Colors(t.Tool == tool ? "AccentToggle" : null, "FgHover").Tip(t.Tip).Named(t.Title).State(t.Tool == tool ? Texts.Markdown_Selected : "").Does(() => Pick(t.Tool)))]).Named(Texts.Media_Tools);
        var inks = Kit.Row(6, [.. Inks.Select(i => new SoftButton
        {
            Width = 20, Height = 20, CornerRadius = new CornerRadius(10), HoverFill = Tokens.Clear, Padding = new Thickness(0),
            Content = new Ellipse { Width = 16, Height = 16, Fill = Tokens.Fixed(i.Rgb), Stroke = Tokens.Brush("Fg", i.Color == color ? 0.9 : 0.25), StrokeThickness = i.Color == color ? 2 : 1 },
        }.Named(i.Name).State(i.Color == color ? Texts.Markdown_Selected : "").Does(() => { color = i.Color; bar.Child = Bar(); }))]).Named(Texts.Media_Colors);
        if (undo.Parent is Panel old) old.Children.Remove(undo);
        return Kit.Line(12, ("Auto", tools), ("Auto", new Border { Width = 1, Height = 18, Background = Tokens.Brush("Hairline") }), ("*", inks), ("Auto", undo),
            ("Auto", SoftButton.Ghost(Texts.Media_CancelDrawing, () => Draw(false))), ("Auto", SoftButton.Action(Texts.Media_Done, () => _ = DoneAsync(), prominent: true))).Pad(14, 8, 14, 8);
    }

    private void Pick(AnnotationTool next)
    {
        StopWriting(true);
        tool = next;
        bar.Child = Bar();
    }

    private void Undo()
    {
        if (strokes.Count > 0) strokes.RemoveAt(strokes.Count - 1);
        Paint();
        Buttons();
    }

    /// <summary>From 0 to 1 of the image.</summary>
    private AnnotationPoint At(PointerRoutedEventArgs e)
    {
        var p = e.GetCurrentPoint(ink).Position;
        return new AnnotationPoint(p.X / Math.Max(1, sheet.Width), p.Y / Math.Max(1, sheet.Height));
    }

    private void Pressed(object sender, PointerRoutedEventArgs e)
    {
        if (!drawing || writing is { } w && ReferenceEquals(e.OriginalSource, w.Box)) return;
        ink.CapturePointer(e.Pointer);
        if (tool is AnnotationTool.Draw or AnnotationTool.Arrow) current = new AnnotationStroke(tool, color, [At(e)], "");
    }

    private void Moved(object sender, PointerRoutedEventArgs e)
    {
        if (current is null) return;
        if (tool == AnnotationTool.Arrow && current.points.Count > 1) current.points.RemoveAt(1);
        current.points.Add(At(e));
        Paint();
    }

    private void Released(object sender, PointerRoutedEventArgs e)
    {
        ink.ReleasePointerCapture(e.Pointer);
        if (!drawing) return;
        switch (tool)
        {
            case AnnotationTool.Text: StopWriting(true); Write(At(e)); break;
            case AnnotationTool.Erase:
                if (Rust.AnnotationNearest(strokes, At(e), sheet.Width, sheet.Height) is { } i) strokes.RemoveAt((int)i);
                break;
            default: if (current is not null) strokes.Add(current); current = null; break;
        }
        Paint();
        Buttons();
    }

    private void Write(AnnotationPoint at)
    {
        var box = Fields.Text("", Texts.Media_Label, 180, label: Texts.Media_Label);
        box.KeyDown += (_, e) => { if (e.Key == VirtualKey.Enter) { StopWriting(true); e.Handled = true; } };
        writing = (box, at);
        Paint();
        box.Loaded += (_, _) => box.Focus(FocusState.Programmatic);
    }

    private void StopWriting(bool keep)
    {
        if (writing is not { } w) return;
        writing = null;
        if (keep && w.Box.Text.Trim() is { Length: > 0 } words) strokes.Add(new AnnotationStroke(AnnotationTool.Text, color, [w.At], words));
        Paint();
        Buttons();
        Focus(FocusState.Programmatic);
    }

    private void Paint()
    {
        ink.Children.Clear();
        Layer(ink, current is null ? strokes : [.. strokes, current], sheet.Width, sheet.Height);
        if (writing is not { } w) return;
        Canvas.SetLeft(w.Box, w.At.x * sheet.Width);
        Canvas.SetTop(w.Box, w.At.y * sheet.Height - 14);
        ink.Children.Add(w.Box);
    }

    private static void Layer(Canvas into, List<AnnotationStroke> strokes, double width, double height)
    {
        if (double.IsNaN(width) || strokes.Count == 0) return;
        foreach (var shape in Rust.AnnotationLayer(strokes, width, height))
        {
            if (shape is AnnotationShape.Lines l)
            {
                foreach (var path in l.paths)
                {
                    var line = new Polyline { Stroke = Ink(l.color), StrokeThickness = l.width, StrokeLineJoin = PenLineJoin.Round, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round };
                    foreach (var p in path) line.Points.Add(new Point(p.x, p.y));
                    into.Children.Add(line);
                }
            }
            else if (shape is AnnotationShape.Label t)
            {
                var text = Kit.Text(t.text, t.size, "Fg", FontWeights.SemiBold).Named(t.accessibilityLabel);
                text.Foreground = Ink(t.color);
                text.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
                Canvas.SetLeft(text, t.center.x - text.DesiredSize.Width / 2);
                Canvas.SetTop(text, t.center.y - text.DesiredSize.Height / 2);
                into.Children.Add(text);
            }
        }
    }

    private static SolidColorBrush Ink(AnnotationColor color) => Tokens.Fixed(Inks.First(i => i.Color == color).Rgb);

    /// <summary>The image with its strokes takes the place of the image, and is what "Add to chat" gives.</summary>
    private async Task DoneAsync()
    {
        StopWriting(true);
        if (strokes.Count > 0 && picture is not null)
        {
            var scale = XamlRoot.RasterizationScale;
            // At the size of the image, up to what a surface can hold.
            var fit = Math.Min(1, 4096 / Math.Max(size.Width, size.Height));
            var (w, h) = (size.Width * fit / scale, size.Height * fit / scale);
            var layer = new Canvas { Width = w, Height = h };
            Layer(layer, strokes, w, h);
            var whole = new Grid { Width = w, Height = h, Children = { new Image { Source = picture, Stretch = Stretch.Fill }, layer } };
            var far = new Canvas { Width = 0, Height = 0, Children = { whole } };
            Canvas.SetLeft(whole, -20_000);
            stage.Children.Add(far);
            whole.UpdateLayout();
            var target = new RenderTargetBitmap();
            await target.RenderAsync(whole);
            stage.Children.Remove(far);
            var path = WindowsFiles.Temporary("annotated", ".png");
            if (await WindowsFiles.SavePngAsync(target, path))
            {
                annotated = path;
                Put(target, new Size(target.PixelWidth, target.PixelHeight));
            }
        }
        Draw(false);
    }

    private async Task AddAsync()
    {
        var path = annotated ?? file?.LocalPath;
        if (path is null && file?.Data is { } data)
        {
            path = WindowsFiles.Temporary("image", System.IO.Path.GetExtension(file.FileName) is { Length: > 1 } kind ? kind : ".png");
            await System.IO.File.WriteAllBytesAsync(path, data);
        }
        if (path is not null) services.Conversation.Composer?.Attach(path);
        Close();
    }

    private void Key(object sender, KeyRoutedEventArgs e)
    {
        var typing = FocusManager.GetFocusedElement(XamlRoot) is TextBox;
        if (e.Key == VirtualKey.Escape && drawing)
        {
            Draw(false);
            e.Handled = true;
        }
        else if (typing) return;
        else if (!drawing && e.Key is VirtualKey.Left or VirtualKey.Right && !drawing)
        {
            Go(e.Key == VirtualKey.Left ? -1 : 1);
            e.Handled = true;
        }
        else if (drawing && e.Key == VirtualKey.Z && Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down))
        {
            Undo();
            e.Handled = true;
        }
        else if (drawing && Array.Find(Tools, t => t.Key == e.Key) is { Title: not null } picked)
        {
            Pick(picked.Tool);
            e.Handled = true;
        }
    }
}
