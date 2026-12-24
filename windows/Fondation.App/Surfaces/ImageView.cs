using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using Fondation.App.Controls;
using Fondation.App.Documents;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using uniffi.fondation_client_core;
using Windows.Storage.Streams;

namespace Fondation.App.Surfaces;

/// <summary>
/// An image of the project (imagePreview): its size, four buttons for the zoom, then the image over a checkerboard. Ctrl
/// and the wheel, or two fingers, zoom too.
/// </summary>
internal sealed partial class ImageView : UserControl
{
    private readonly OpenFile file;
    private readonly TextBlock size = Kit.Text("", 11.5, "TextMuted").Id("fd.files.image.size");
    private readonly TextBlock label = Kit.Text("", 11.5, "TextMuted", mono: true).Id("fd.files.image.zoom");
    private readonly SoftButton fit, actual;
    private readonly ScrollViewer scroll = new() { HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollMode = ScrollMode.Auto, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    private readonly ContentPresenter host = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch };
    private PreviewZoom zoom = new(true, 1);
    private Grid? sheet;
    private (int Width, int Height) pixels;
    private double pinch = 1;

    public ImageView(OpenFile file)
    {
        this.file = file;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        (label.MinWidth, label.TextAlignment) = (40, TextAlignment.Right);
        fit = Button("arrow.up.left.and.arrow.down.right", Texts.Files_FitImage, new PreviewZoomStep.Fit(), "fd.files.image.fit");
        actual = Button("1.square", Texts.Files_ActualSize, new PreviewZoomStep.ActualSize(), "fd.files.image.actual");
        var less = Button("minus.magnifyingglass", Texts.Markdown_ZoomOut, new PreviewZoomStep.Out(), "fd.files.image.out");
        var more = Button("plus.magnifyingglass", Texts.Markdown_ZoomIn, new PreviewZoomStep.In(), "fd.files.image.in");
        var bar = Kit.Line(2, ("*", size), ("Auto", label), ("Auto", less), ("Auto", more), ("Auto", fit), ("Auto", actual)).With(g => { g.Height = 30; g.Padding = new Thickness(10, 0, 10, 0); });
        host.Content = file.Loading ? new ProgressRing { Width = 16, Height = 16 } : file.Bytes is null ? DocumentPreview.Message(Rust.ImageFailure(false)) : null;
        Content = Kit.Stack(0, ("Auto", bar), ("Auto", Kit.Rule("Border")), ("*", host));
        scroll.SizeChanged += (_, _) => Lay();
        scroll.AddHandler(PointerWheelChangedEvent, new PointerEventHandler((_, e) =>
        {
            if (!e.KeyModifiers.HasFlag(Windows.System.VirtualKeyModifiers.Control)) return;
            e.Handled = true;
            Step(e.GetCurrentPoint(scroll).Properties.MouseWheelDelta > 0 ? new PreviewZoomStep.In() : new PreviewZoomStep.Out());
        }), true);
        Say();
        if (file.Bytes is not null) _ = ReadAsync(file.Bytes);
    }

    private SoftButton Button(string symbol, string name, PreviewZoomStep step, string id)
    {
        // Fluent has no "1:1" sign: the words.
        UIElement face = symbol == "1.square" ? Kit.Text("1:1", 11, "TextMuted", Microsoft.UI.Text.FontWeights.SemiBold) : Conversation.Rows.Symbol(symbol, 14, "TextMuted");
        return new SoftButton { Width = 26, Height = 26, Content = face }.Colors(null, "Fg06").Does(() => Step(step)).Tip(name).Named(name, id);
    }

    private async Task ReadAsync(byte[] data)
    {
        try
        {
            using var stream = new InMemoryRandomAccessStream();
            await stream.WriteAsync(data.AsBuffer());
            stream.Seek(0);
            var picture = new BitmapImage();
            await picture.SetSourceAsync(stream);
            pixels = (picture.PixelWidth, picture.PixelHeight);
            var image = new Image { Source = picture, Stretch = Stretch.Fill }.Id("fd.files.image");
            AutomationProperties.SetName(image, Texts.Files_ZoomOf.Fill(("name", Path.GetFileName(file.Path))));
            sheet = new Grid
            {
                Margin = new Thickness(12), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, Children = { new Checkers(), image },
                ManipulationMode = ManipulationModes.Scale | ManipulationModes.TranslateX | ManipulationModes.TranslateY,
            };
            sheet.ManipulationStarted += (_, _) => pinch = Rust.ImagePinchBase(zoom, scroll.ViewportWidth, pixels.Width);
            sheet.ManipulationDelta += (_, e) =>
            {
                if (e.Cumulative.Scale is not 1) Step(new PreviewZoomStep.Pinch(pinch, e.Cumulative.Scale));
                scroll.ChangeView(scroll.HorizontalOffset - e.Delta.Translation.X, scroll.VerticalOffset - e.Delta.Translation.Y, null, true);
            };
            scroll.Content = sheet;
            host.Content = scroll;
            size.Text = Rust.ImageSizeLabel((uint)pixels.Width, (uint)pixels.Height, file.Size);
            Lay();
        }
        catch (Exception e) when (e is COMException or ArgumentException) { host.Content = DocumentPreview.Message(Rust.ImageFailure(true)); }
    }

    private void Step(PreviewZoomStep step)
    {
        zoom = Rust.ImageZoom(zoom, step);
        Say();
        Lay();
    }

    private void Say()
    {
        label.Text = Rust.PreviewZoomLabel(zoom);
        foreach (var (button, on) in new[] { (fit, zoom.fit), (actual, zoom is { fit: false, scale: 1 }) })
        {
            button.Background = on ? Tokens.Brush("Pill") : Tokens.Clear;
            button.State(on ? Texts.Question_Selected : "");
        }
    }

    private void Lay()
    {
        if (sheet is null || scroll.ActualWidth < 1) return;
        var scale = zoom.fit ? Rust.ImageFitScale(scroll.ActualWidth, scroll.ActualHeight, pixels.Width, pixels.Height) : zoom.scale;
        (sheet.Width, sheet.Height) = (Math.Max(1, pixels.Width * scale), Math.Max(1, pixels.Height * scale));
    }

    /// <summary>Squares of 8 under what is transparent.</summary>
    private sealed partial class Checkers : Grid
    {
        public Checkers()
        {
            SizeChanged += (_, e) =>
            {
                Children.Clear();
                var (w, h) = ((int)Math.Min(4096, e.NewSize.Width), (int)Math.Min(4096, e.NewSize.Height));
                if (w > 0 && h > 0) Children.Add(new Image { Source = Paint(w, h), Stretch = Stretch.None, HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top });
            };
        }

        private static WriteableBitmap Paint(int width, int height)
        {
            var bitmap = new WriteableBitmap(width, height);
            var data = new byte[width * height * 4];
            // Gray at 12 percent, with its alpha in the colors.
            for (var y = 0; y < height; y++)
            {
                for (var x = 0; x < width; x++)
                {
                    if ((x / 8 + y / 8) % 2 != 0) continue;
                    var i = (y * width + x) * 4;
                    (data[i], data[i + 1], data[i + 2], data[i + 3]) = (15, 15, 15, 31);
                }
            }
            data.CopyTo(bitmap.PixelBuffer);
            bitmap.Invalidate();
            return bitmap;
        }
    }
}
