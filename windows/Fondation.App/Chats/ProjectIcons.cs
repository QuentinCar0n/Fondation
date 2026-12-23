using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using uniffi.fondation_client_core;
using Windows.Graphics.Imaging;
using Path = System.IO.Path;

namespace Fondation.App.ChatViews;

/// <summary>
/// The icons that projects bring (an app icon, a favicon, a logo), from the machine and kept on the disk, and those a
/// person chose (ProjectIcons.swift, ProjectIconPicker.swift). The core says when to read what. On the UI thread.
/// </summary>
internal sealed class ProjectIcons
{
    private readonly AppServices services;
    private readonly ProjectIconStore store = new();
    private readonly Dictionary<string, ImageSource> images = [];
    private readonly Dictionary<string, string> ids = [];

    public ProjectIcons(AppServices services)
    {
        this.services = services;
        services.Shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(services.Shell.Projects)) Sync(); };
        services.Prefs.Changed += key => { if (key.StartsWith(Rust.ProjectIconKeys("", "")[1], StringComparison.Ordinal)) services.Post(() => Changed?.Invoke()); };
        Sync();
    }

    /// <summary>The one of the window: a badge knows only a name.</summary>
    public static ProjectIcons? Shared { get; set; }

    /// <summary>An icon came, went, or was chosen.</summary>
    public event Action? Changed;

    /// <summary>The stored choice of a person, "" without one.</summary>
    public string ChoiceOf(string name) => services.Prefs.Text(Rust.ProjectIconKeys("", name)[1]);

    /// <summary>What is known now; the rest comes with <see cref="Changed"/>.</summary>
    public ImageSource? ImageOf(string name)
    {
        Follow(store.Request(null, name));
        return ids.TryGetValue(name, out var id) ? images.GetValueOrDefault(id) : null;
    }

    public void Choose(string projectId, string name, string stored)
    {
        foreach (var key in Rust.ProjectIconKeys(projectId, name))
        {
            if (stored.Length == 0) services.Prefs.Reset(key); else services.Prefs.Set(key, stored);
        }
    }

    private void Sync()
    {
        ids.Clear();
        foreach (var p in services.Shell.Projects) ids.TryAdd(p.Name, p.Id);
        if (services.Core.BaseUrl is not { } url) return;
        if (store.Sync(url.ToString(), new Dictionary<string, string>(ids))) images.Clear();
        Changed?.Invoke();
    }

    private async void Follow(ProjectIconStep step)
    {
        try
        {
            while (step is not ProjectIconStep.Nothing) step = await TakeAsync(step);
        }
        // A full disk, a file in use: the generated icon stays.
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or COMException) { services.Log($"icon of a project: {e.GetType().Name}"); }
    }

    private async Task<ProjectIconStep> TakeAsync(ProjectIconStep step)
    {
        static string At(string folder, string file) => Path.Combine(AppPaths.Root, "cache", folder.Replace('/', Path.DirectorySeparatorChar), file);
        if (step is ProjectIconStep.ReadDisk read)
        {
            var path = At(read.folder, read.imageFile);
            var image = File.Exists(path) ? await DrawAsync(await File.ReadAllBytesAsync(path)) : null;
            Keep(read.projectId, image);
            return store.DiskRead(read.projectId, image is not null);
        }
        var fetch = (ProjectIconStep.Fetch)step;
        var tag = At(fetch.folder, fetch.etagFile);
        var file = Path.ChangeExtension(tag, ".img");
        var known = fetch.useEtag && File.Exists(tag) ? await File.ReadAllTextAsync(tag) : "";
        var answer = await services.Core.BytesAsync(fetch.call.path, known, TimeSpan.FromMilliseconds(fetch.call.timeoutMs));
        var drawn = answer is { Status: 200, Data: { } data } ? await DrawAsync(data) : null;
        switch (store.Fetched(fetch.projectId, fetch.@base, (ushort)answer.Status, drawn is not null))
        {
            case ProjectIconAnswer.Show:
                Keep(fetch.projectId, drawn);
                Directory.CreateDirectory(Path.GetDirectoryName(file)!);
                await File.WriteAllBytesAsync(file, answer.Data!);
                if (answer.ETag.Length > 0) await File.WriteAllTextAsync(tag, answer.ETag); else File.Delete(tag);
                break;
            case ProjectIconAnswer.Remove:
                Keep(fetch.projectId, null);
                if (!Directory.Exists(Path.GetDirectoryName(file))) break;
                File.Delete(file);
                File.Delete(tag);
                break;
            case ProjectIconAnswer.Generated:
                Keep(fetch.projectId, null);
                break;
        }
        return new ProjectIconStep.Nothing();
    }

    private void Keep(string id, ImageSource? image)
    {
        if (image is null ? !images.Remove(id) : ReferenceEquals(images.GetValueOrDefault(id), image)) return;
        if (image is not null) images[id] = image;
        Changed?.Invoke();
    }

    /// <summary>At most 256 pixels, the largest picture of an ICO, without its empty margins; null: not a picture.</summary>
    private static async Task<ImageSource?> DrawAsync(byte[] data)
    {
        const uint most = 256;
        using var stream = new MemoryStream(data);
        try
        {
            if (System.Text.Encoding.UTF8.GetString(data, 0, Math.Min(data.Length, 1024)).Contains("<svg", StringComparison.OrdinalIgnoreCase))
            {
                var drawing = new SvgImageSource { RasterizePixelWidth = most, RasterizePixelHeight = most };
                return await drawing.SetSourceAsync(stream.AsRandomAccessStream()) == SvgImageSourceLoadStatus.Success ? drawing : null;
            }
            var decoder = await BitmapDecoder.CreateAsync(stream.AsRandomAccessStream());
            var frame = await decoder.GetFrameAsync(0);
            for (uint i = 1; i < decoder.FrameCount; i++)
            {
                var next = await decoder.GetFrameAsync(i);
                if (next.PixelWidth > frame.PixelWidth) frame = next;
            }
            var scale = Math.Min(1, most / (double)Math.Max(frame.PixelWidth, frame.PixelHeight));
            var (w, h) = ((uint)Math.Max(1, frame.PixelWidth * scale), (uint)Math.Max(1, frame.PixelHeight * scale));
            var transform = new BitmapTransform { ScaledWidth = w, ScaledHeight = h, InterpolationMode = BitmapInterpolationMode.Fant };
            var pixels = (await frame.GetPixelDataAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, transform, ExifOrientationMode.IgnoreExifOrientation, ColorManagementMode.DoNotColorManage)).DetachPixelData();
            var alpha = new byte[w * h];
            for (var i = 0; i < alpha.Length; i++) alpha[i] = pixels[i * 4 + 3];
            if (Rust.IconCrop(alpha, w, h) is { } crop)
            {
                var cut = new byte[crop.side * crop.side * 4];
                for (uint y = 0; y < crop.side; y++) Array.Copy(pixels, ((crop.y + y) * w + crop.x) * 4, cut, y * crop.side * 4, crop.side * 4);
                (pixels, w, h) = (cut, crop.side, crop.side);
            }
            var image = new WriteableBitmap((int)w, (int)h);
            using (var target = image.PixelBuffer.AsStream()) await target.WriteAsync(pixels);
            image.Invalidate();
            return image;
        }
        catch (Exception e) when (e is COMException or ArgumentException) { return null; }
    }

    /// <summary>What a person chose, drawn in a square; null: nothing that can be drawn (ProjectIconGlyph).</summary>
    public static FrameworkElement? Glyph(ProjectIconChoice? choice, double size)
    {
        TextBlock Letters(string text, double part, Brush ink, bool bold) => new()
        {
            Text = text, FontSize = size * part, FontWeight = bold ? FontWeights.Bold : FontWeights.Normal, Foreground = ink, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
            IsTextScaleFactorEnabled = false,
        };
        switch (choice)
        {
            case ProjectIconChoice.Lucide l when LucideSet.Paths.ContainsKey(l.name):
                return new LucideIcon(l.name, size * 0.72, Tokens.Fixed(ColorOf(l.color)));
            case ProjectIconChoice.Emoji e:
                return Letters(e.emoji, 0.72, Tokens.Brush("Fg"), false);
            case ProjectIconChoice.Monogram m:
                var part = new System.Globalization.StringInfo(m.letters).LengthInTextElements > 1 ? 0.46 : 0.56;
                return new Border { Width = size, Height = size, CornerRadius = new CornerRadius(size * 0.25), Background = Tokens.Fixed(ColorOf(m.color), 0.16), Child = Letters(m.letters, part, Tokens.Fixed(ColorOf(m.color)), true) };
            case ProjectIconChoice.File f when File.Exists(f.path):
                var picture = new BitmapImage { DecodePixelType = DecodePixelType.Logical, DecodePixelWidth = (int)Math.Ceiling(size), UriSource = new Uri(f.path) };
                return new Border { Width = size, Height = size, CornerRadius = new CornerRadius(size * 0.25), Background = new ImageBrush { ImageSource = picture, Stretch = Stretch.Uniform } };
            default:
                return null;
        }
    }

    public static uint ColorOf(string value)
    {
        var all = Rust.ProjectIconColors();
        return (all.Find(c => c.value == value) ?? all[0]).color;
    }
}

/// <summary>An icon of the Lucide set, in lines (LucideIcon).</summary>
internal sealed partial class LucideIcon : UserControl
{
    public LucideIcon(string name, double size, Brush ink)
    {
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Center;
        VerticalAlignment = VerticalAlignment.Center;
        var line = new Microsoft.UI.Xaml.Shapes.Path
        {
            Data = VectorIcon.Geometry(LucideSet.Paths[name]), Stroke = ink, StrokeThickness = 2, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round, StrokeLineJoin = PenLineJoin.Round,
        };
        Content = new Viewbox { Width = size, Height = size, Child = new Canvas { Width = 24, Height = 24, Children = { line } } };
        this.Decorative();
    }
}
