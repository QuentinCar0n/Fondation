using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using uniffi.fondation_client_core;
using Windows.Foundation;

namespace Fondation.App.Markdown;

/// <summary>An image on its own line, and its words under it (MarkdownImageBlock.swift).</summary>
internal sealed partial class ImageBlock : UserControl
{
    public ImageBlock(string url, string alt, MarkdownContext context)
    {
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Left;
        MaxWidth = ImageTile.Most;
        var name = alt.Length > 0 ? alt : Texts.Markdown_Image;
        if (Rust.MarkdownMediaSource(url) is null)
        {
            Content = Kit.Box(Kit.Text(Texts.Markdown_ImageUnavailable, 12, "TextMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Center), radius: 10)
                .With(b => { b.Height = 56; b.MinWidth = 200; b.Background = Tokens.Brush("TextMuted", 0.12); }).Named(name);
            return;
        }
        Content = Kit.Column(6, new ImageTile(url, alt, context),
            alt.Length == 0 ? null : Kit.Text(alt, 12, "TextMuted", wrap: true).With(t => { t.IsTextSelectionEnabled = true; t.HorizontalAlignment = HorizontalAlignment.Left; }));
    }
}

/// <summary>
/// The image itself, in its proportions from the first frame when they are known: a box that shimmers, the
/// picture, or why it did not come (MarkdownImageTile.swift).
/// </summary>
internal sealed partial class ImageTile : UserControl
{
    public const double Most = 420, MostHeight = 520;

    /// <summary>The sizes seen since the start: a tile that comes back has its place at once.</summary>
    private static readonly Dictionary<string, Size> Sizes = [];

    private readonly string url, alt;
    private readonly MarkdownContext context;
    private readonly SoftButton box = new() { HoverFill = Tokens.Clear, Padding = new Thickness(0), CornerRadius = new CornerRadius(12) };
    private MediaFile? file;
    private bool asked;

    public ImageTile(string url, string alt, MarkdownContext context)
    {
        (this.url, this.alt, this.context) = (url, alt, context);
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Left;
        Content = box;
        box.BorderBrush = Tokens.Brush("Fg", 0.08);
        box.BorderThickness = new Thickness(0.5);
        box.Tip(Texts.Markdown_ImageTip);
        box.Does(() => { if (file?.Data is not null) MediaViewer.Open(context.Services, context.Images.Count > 0 ? context.Images : [(url, alt)], At(), context.ThreadId); });
        ContextRequested += Menu;
        if (context.Services.Conversation.Media.Known(url, context.ThreadId, Pixels) is { } known) _ = ShowAsync(known, false);
        else
        {
            Wait(0);
            // Asked when the tile comes near the screen.
            EffectiveViewportChanged += (sender, e) => { if (!asked && e.BringIntoViewDistanceY < 800) _ = LoadAsync(); };
        }
    }

    /// <summary>One width for every image, so that each is asked once.</summary>
    private static uint Pixels => (uint)(2 * Most);

    private string Label => alt.Length > 0 ? alt : Texts.Markdown_Image;

    private int At() => Math.Max(0, context.Images.ToList().FindIndex(i => i.Url == url));

    private async Task LoadAsync()
    {
        asked = true;
        var media = context.Services.Conversation.Media;
        if (!Sizes.ContainsKey(url) && await media.MetaAsync(url, context.ThreadId) is { Width: > 0, Height: > 0 } meta)
        {
            Sizes[url] = new Size(meta.Width, meta.Height);
            Wait(0);
        }
        var got = await media.LoadAsync(url, context.ThreadId, Pixels, part => DispatcherQueue.TryEnqueue(() => { if (file is null) Wait(part); }));
        if (got.Data is not null) await ShowAsync(got, true);
        else Failed(got);
    }

    private async Task ShowAsync(MediaFile got, bool fade)
    {
        if (await Pictures.OfAsync(got.Data!, (int)Pixels) is not { } picture)
        {
            Failed(got with { Error = Rust.MarkdownMediaError(new MarkdownMediaFailure.Undecodable()) });
            return;
        }
        file = got;
        // A smaller copy of a big image has the size of the image.
        if (!Sizes.ContainsKey(url)) Sizes[url] = got.Width > 0 && got.Height > 0 ? new Size(got.Width, got.Height) : picture.Size;
        Fit();
        var image = new Image { Source = picture.Source, Stretch = Stretch.UniformToFill };
        box.Content = image;
        box.Named(Texts.Markdown_ZoomableImage.Fill(("label", Label)));
        if (fade && !Motion.Reduced) Motion.To(image, "Opacity", 1, TimeSpan.FromMilliseconds(250), 0);
    }

    private void Fit()
    {
        var natural = Sizes.GetValueOrDefault(url, new Size(560, 420));
        var ratio = natural.Width / Math.Max(1, natural.Height);
        var width = Math.Min(Most, Math.Min(Math.Max(natural.Width / Math.Max(1, XamlRoot?.RasterizationScale ?? 1), 48), MostHeight * ratio));
        (box.Width, box.Height) = (width, width / ratio);
    }

    private void Wait(double part)
    {
        Fit();
        if (box.Content is not Grid waiting)
        {
            box.Content = waiting = new Grid { Background = Tokens.Brush("TextMuted", 0.12) };
            waiting.Children.Add(Kit.Icon(AppIcon.Image, 20, "TextMuted").With(i => { i.Opacity = 0.45; i.HorizontalAlignment = HorizontalAlignment.Center; i.VerticalAlignment = VerticalAlignment.Center; }));
            waiting.Children.Add(Shimmer());
        }
        box.Named(Texts.Markdown_LoadingImage.Fill(("label", Label)));
        if (part <= 0) return;
        if (waiting.Children.Count < 3)
        {
            waiting.Children.Add(new Border
            {
                Width = 38, Height = 38, CornerRadius = new CornerRadius(19), Background = Glass.Brush(), Margin = new Thickness(8), HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Bottom, Child = new ProgressRing { Width = 22, Height = 22, MinWidth = 0, MinHeight = 0, IsIndeterminate = false, Maximum = 1 }.Named(Texts.Markdown_Downloading),
            });
        }
        ((ProgressRing)((Border)waiting.Children[2]).Child).Value = Math.Max(0.03, part);
    }

    /// <summary>A light that crosses the box once in 1.4 s.</summary>
    private static Border Shimmer()
    {
        var light = new LinearGradientBrush { StartPoint = new Point(0, 0.5), EndPoint = new Point(1, 0.5) };
        var veil = Tokens.Color("Fg");
        foreach (var (at, a) in new[] { (0.0, 0), (0.5, 18), (1.0, 0) }) light.GradientStops.Add(new GradientStop { Offset = at, Color = Windows.UI.Color.FromArgb((byte)a, veil.R, veil.G, veil.B) });
        var band = new Border { Background = light };
        if (Motion.Reduced) return band.Shown(false);
        Motion.Loop(band, t =>
        {
            var p = t % 1.4 / 1.4;
            (light.StartPoint, light.EndPoint) = (new Point(-0.55 + 1.55 * p, 0.5), new Point(1.55 * p, 0.5));
        });
        return band;
    }

    private void Failed(MediaFile got)
    {
        file = null;
        var error = got.Error ?? Rust.MarkdownMediaError(new MarkdownMediaFailure.Undecodable());
        SoftButton? open = null;
        if (got.HostPath is { } path && error.reason != "outside-workspace" && context.Services.Core.BaseUrl is not null)
        {
            open = SoftButton.Action(Texts.Markdown_OpenOnPc, height: 24);
            open.Click += async (_, _) =>
            {
                var words = (TextBlock)((StackPanel)open.Content).Children[0];
                (open.IsEnabled, words.Text) = (false, Texts.Markdown_Opening);
                await context.Services.Conversation.Media.OpenOnHostAsync(path, context.ThreadId);
                (open.IsEnabled, words.Text) = (true, Texts.Markdown_OpenOnPc);
            };
        }
        var retry = SoftButton.Action(Texts.Thread_Retry, () =>
        {
            context.Services.Conversation.Media.Forget(url, context.ThreadId);
            Content = box;
            box.Content = null;
            Wait(0);
            _ = LoadAsync();
        }, height: 24);
        var name = got.FileName.Length > 0 ? got.FileName : Label;
        Content = Kit.Box(Kit.Line(8,
            ("Auto", Kit.Box(Kit.Icon(AppIcon.Image, 14, "TextMuted"), radius: 8).With(b => { (b.Width, b.Height) = (34, 34); b.Background = Tokens.Brush("TextMuted", 0.12); })),
            ("*", Kit.Column(1, Kit.Text(name, 13, "Text", FontWeights.Medium), Kit.Text(error.message, 11, "TextMuted", wrap: true).With(t => t.MaxLines = 2)).With(p => p.VerticalAlignment = VerticalAlignment.Center)),
            ("Auto", retry), ("Auto", open)), radius: 12, padding: new Thickness(8)).With(b => b.Background = Tokens.Brush("TextMuted", 0.08))
            .Named(Texts.Markdown_ImageFailed.Fill(("label", Label), ("message", error.message)));
        Motion.FadeIn((UIElement)Content);
    }

    private void Menu(UIElement sender, ContextRequestedEventArgs e)
    {
        e.Handled = true;
        var isFile = Rust.MarkdownMediaSource(url)?.source is not MarkdownMediaSource.Web;
        LinkMenus.ShowMedia(url, isFile, false, context, this, e.TryGetPosition(this, out var at) ? at : null);
    }
}

/// <summary>Pictures of WinUI from the bytes of a file.</summary>
internal static class Pictures
{
    /// <summary>Null for a file that is not a picture Windows can read. <paramref name="width"/>: decoded no larger, 0: whole.</summary>
    public static async Task<(ImageSource Source, Size Size)?> OfAsync(byte[] data, int width = 0)
    {
        try
        {
            using var stream = new Windows.Storage.Streams.InMemoryRandomAccessStream();
            await stream.WriteAsync(System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions.AsBuffer(data));
            stream.Seek(0);
            var start = System.Text.Encoding.UTF8.GetString(data, 0, Math.Min(data.Length, 512)).TrimStart('\uFEFF', ' ', '\r', '\n', '\t');
            if (start.StartsWith("<svg", StringComparison.OrdinalIgnoreCase) || (start.StartsWith("<?xml", StringComparison.OrdinalIgnoreCase) && start.Contains("<svg", StringComparison.OrdinalIgnoreCase)))
            {
                var svg = new SvgImageSource();
                if (width > 0) svg.RasterizePixelWidth = width;
                return await svg.SetSourceAsync(stream) == SvgImageSourceLoadStatus.Success ? (svg, new Size(560, 420)) : null;
            }
            // The size with the rotation of the camera applied, before the pixels.
            var decoder = await Windows.Graphics.Imaging.BitmapDecoder.CreateAsync(stream);
            var size = new Size(decoder.OrientedPixelWidth, decoder.OrientedPixelHeight);
            stream.Seek(0);
            var bitmap = new BitmapImage();
            if (width > 0 && size.Width > width) bitmap.DecodePixelWidth = width;
            await bitmap.SetSourceAsync(stream);
            return (bitmap, size);
        }
        // Not a picture, or one without its decoder (HEIC).
        catch (Exception e) when (e is System.Runtime.InteropServices.COMException or ArgumentException or OutOfMemoryException or InvalidOperationException) { return null; }
    }
}
