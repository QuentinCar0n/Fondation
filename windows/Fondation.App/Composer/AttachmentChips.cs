using Fondation.App.Chats;
using Fondation.App.ChatViews;
using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Media.Imaging;
using uniffi.fondation_client_core;
using Path = System.IO.Path;

namespace Fondation.App.Composer;

/// <summary>The files of messages on this PC: the one they were made from, else a copy from the daemon.</summary>
internal static class AttachmentFiles
{
    private static readonly Dictionary<string, Task<string?>> Asked = [];

    public static async Task<string?> LocalAsync(AppServices services, AttachmentTray tray, TurnAttachment a)
    {
        if (tray.OriginOf(a) is { } own) return own;
        if (Asked.TryGetValue(a.hashBlake3, out var before) && await before is { } known && File.Exists(known)) return known;
        var name = string.Concat(a.filename.Split(Path.GetInvalidFileNameChars()));
        var folder = Path.Combine(Path.GetTempPath(), "fondation-files", a.hashBlake3[..Math.Min(16, a.hashBlake3.Length)]);
        return await (Asked[a.hashBlake3] = services.Core.DownloadAsync("/api/assets/" + a.hashBlake3, Path.Combine(folder, name.Length > 0 ? name : "file")));
    }

    /// <summary>Opens it with the program of its type; the sound of Windows when there is no file.</summary>
    public static async Task OpenAsync(AppServices services, AttachmentTray tray, TurnAttachment a)
    {
        if (await LocalAsync(services, tray, a) is not { } path || !services.OpenFile(path)) ThreadRowView.Beep();
    }
}

/// <summary>The picture of an image, small and square, or the icon of another file.</summary>
public sealed partial class AttachmentPicture : UserControl
{
    internal AttachmentPicture(AppServices services, AttachmentTray tray, TurnAttachment a, double size, double radius) : this(a.filename, a.mime, size, radius) => _ = Fill(AttachmentFiles.LocalAsync(services, tray, a));

    public AttachmentPicture(Upload upload, double size, double radius) : this(upload.Name, upload.Mime, size, radius) => _ = Fill(Task.FromResult<string?>(upload.Path));

    private readonly Border frame;
    private readonly bool image;
    private readonly double size;

    private AttachmentPicture(string name, string mime, double size, double radius)
    {
        IsTabStop = false;
        this.size = size;
        Width = Height = size;
        var look = Rust.AttachmentLook(name, mime);
        image = look.kind == AttachmentKind.Image;
        var tint = Tokens.Fixed(look.tint & 0xFFFFFF);
        Content = frame = new Border
        {
            CornerRadius = new CornerRadius(radius), Background = image ? Tokens.Brush("Fg08") : Tokens.Fixed(look.tint & 0xFFFFFF, 0.16),
            Child = Kit.Icon(IconOf(look.kind), size * 0.4).With(i => { i.HorizontalAlignment = HorizontalAlignment.Center; if (!image) i.Foreground = tint; i.IconVariant = FluentIcons.Common.IconVariant.Filled; }),
        };
        this.Decorative();
    }

    internal static AppIcon IconOf(AttachmentKind kind) => kind switch
    {
        AttachmentKind.Image => AppIcon.Image, AttachmentKind.Video => AppIcon.Play, AttachmentKind.Audio => AppIcon.Speaker, AttachmentKind.Code => AppIcon.Terminal, AttachmentKind.Archive => AppIcon.Archive,
        AttachmentKind.Text or AttachmentKind.Document => AppIcon.Text, AttachmentKind.Spreadsheet => AppIcon.Usage, _ => AppIcon.File,
    };

    private async Task Fill(Task<string?> file)
    {
        if (!image || await file is not { } path) return;
        try
        {
            // Small from the start: a photo of 40 megapixels stays out of the memory.
            var picture = new BitmapImage { DecodePixelType = DecodePixelType.Logical };
            using var stream = File.OpenRead(path);
            var (wide, high) = (0u, 0u);
            var decoder = await Windows.Graphics.Imaging.BitmapDecoder.CreateAsync(stream.AsRandomAccessStream());
            (wide, high) = (decoder.OrientedPixelWidth, decoder.OrientedPixelHeight);
            if (wide >= high) picture.DecodePixelHeight = (int)size; else picture.DecodePixelWidth = (int)size;
            stream.Position = 0;
            await picture.SetSourceAsync(stream.AsRandomAccessStream());
            frame.Child = null;
            frame.Background = new ImageBrush { ImageSource = picture, Stretch = Stretch.UniformToFill };
        }
        // Not a picture Windows can read, or gone: the icon stays.
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Runtime.InteropServices.COMException or ArgumentException) { }
    }
}

/// <summary>The files of the message in one line: those on their way, then the others; what was refused under them (MacAttachmentChipRow).</summary>
public sealed partial class AttachmentChips : UserControl
{
    private readonly AppServices services;
    private readonly AttachmentTray tray;
    private readonly StackPanel line = new() { Orientation = Orientation.Horizontal, Spacing = 10, Margin = new Thickness(0, 8, 10, 8) };
    private readonly ScrollViewer scroller;
    private readonly Border notice = new();
    private readonly TextBlock words = Kit.Text("", 12, "FgMuted", wrap: true);
    private readonly Dictionary<object, FrameworkElement> chips = [];
    private readonly Dictionary<Upload, Action> rings = [];
    private HashSet<string> sending = [];

    public AttachmentChips(AppServices services, AttachmentTray tray)
    {
        (this.services, this.tray) = (services, tray);
        IsTabStop = false;
        if (!Motion.Reduced) line.ChildrenTransitions = [new AddDeleteThemeTransition(), new RepositionThemeTransition()];
        scroller = new ScrollViewer { Content = line, HorizontalScrollMode = ScrollMode.Enabled, HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden, VerticalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled };
        line.SizeChanged += (_, e) => { if (e.NewSize.Width > e.PreviousSize.Width) scroller.ChangeView(double.MaxValue, null, null); };
        notice.CornerRadius = new CornerRadius(8);
        notice.Background = Tokens.Brush("Amber", 0.1);
        notice.Padding = new Thickness(10, 6, 6, 6);
        notice.Child = Kit.Line(6, ("Auto", Kit.Icon(AppIcon.Warning, 13, "Amber").With(i => i.VerticalAlignment = VerticalAlignment.Top)), ("*", words.Id("fd.composer.attach.notice")), ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Attach_Dismiss, tray.DismissNotice, 18, 9)));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetLiveSetting(words, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        Content = Kit.Column(8, scroller, notice);
        this.While(() => { tray.Changed += Draw; tray.Progressed += Follow; Draw(); }, () => { tray.Changed -= Draw; tray.Progressed -= Follow; });
    }

    private void Follow(Upload u) => rings.GetValueOrDefault(u)?.Invoke();

    private void Draw()
    {
        List<object> all = [.. tray.Uploads, .. tray.Ready];
        foreach (var gone in chips.Keys.Except(all).ToList())
        {
            line.Children.Remove(chips[gone]);
            chips.Remove(gone);
            if (gone is Upload u) rings.Remove(u);
        }
        for (var i = 0; i < all.Count; i++)
        {
            if (chips.TryGetValue(all[i], out var chip))
            {
                if (line.Children.IndexOf(chip) != i) line.Children.Move((uint)line.Children.IndexOf(chip), (uint)i);
            }
            else line.Children.Insert(i, chips[all[i]] = all[i] is Upload u ? Sending(u) : Done((TurnAttachment)all[i], sending.Contains(((TurnAttachment)all[i]).filename)));
            if (all[i] is Upload state) Follow(state);
        }
        sending = [.. tray.Uploads.Select(u => u.Name)];
        scroller.Shown(all.Count > 0);
        words.Text = tray.Notice;
        notice.Shown(tray.Notice.Length > 0);
    }

    private static string Badge(string name, string mime, long size)
    {
        var look = Rust.AttachmentLook(name, mime);
        return size > 0 ? $"{look.badge} · {FileSize.Of(size)}" : look.badge;
    }

    /// <summary>A square of 64 for an image, else a card with the name and a line under it.</summary>
    private static Grid Shape(string name, bool image, FrameworkElement picture, UIElement? veil, TextBlock under, Action open, Action remove, out SoftButton face)
    {
        UIElement body = image ? new Grid { Children = { picture, veil ?? new Border() } } : Kit.Line(9, ("Auto", new Grid { Width = 38, Height = 38, Children = { picture, veil ?? new Border() } }),
            ("Auto", Kit.Column(2, Kit.Text(Middle(name), 12.5, "Fg", FontWeights.SemiBold).With(t => t.MaxWidth = 140), under).With(c => c.VerticalAlignment = VerticalAlignment.Center))).With(g => g.Padding = new Thickness(9, 0, 12, 0));
        face = new SoftButton { Height = image ? 64 : 56, MinWidth = image ? 64 : 0, Padding = new Thickness(0), CornerRadius = new CornerRadius(10), Content = body, HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch }
            .Colors(image ? null : "Fg06", "Fg04", "Border").Does(open);
        var cross = new SoftButton { Width = 18, Height = 18, MinHeight = 18, CornerRadius = new CornerRadius(9), Padding = new Thickness(0), Opacity = 0.85, Content = Kit.Icon(AppIcon.Close, 8).With(i => i.Foreground = Tokens.Fixed(0xFFFFFF)), Background = Tokens.Fixed(0, 0.7), BorderBrush = Tokens.Fixed(0xFFFFFF, 0.2), BorderThickness = new Thickness(1) }
            .Does(remove).Named(Texts.Attach_Remove.Fill(("name", name)), "fd.composer.attach.remove").With(b => { b.HorizontalAlignment = HorizontalAlignment.Right; b.VerticalAlignment = VerticalAlignment.Top; }).Pad(0, -7, -7, 0);
        var grid = new Grid { VerticalAlignment = VerticalAlignment.Center, Children = { face, cross } };
        grid.PointerEntered += (_, _) => cross.Opacity = 1;
        grid.PointerExited += (_, _) => cross.Opacity = 0.85;
        return grid;
    }

    /// <summary>The start and the end of a long name: its extension stays.</summary>
    private static string Middle(string name) => name.Length <= 24 ? name : name[..12] + "…" + name[^11..];

    private Grid Sending(Upload u)
    {
        var image = Rust.AttachmentLook(u.Name, u.Mime).kind == AttachmentKind.Image;
        var ring = new ProgressRing { Width = image ? 26 : 22, Height = image ? 26 : 22, MinWidth = 0, MinHeight = 0, Foreground = Tokens.Fixed(0xFFFFFF), Background = Tokens.Fixed(0xFFFFFF, 0.28), Maximum = 1 };
        var again = Kit.Icon(AppIcon.Refresh, image ? 13 : 11).With(i => { i.Foreground = Tokens.Fixed(0xFFFFFF); i.HorizontalAlignment = HorizontalAlignment.Center; });
        var veil = new Border { CornerRadius = new CornerRadius(image ? 10 : 8), Child = new Grid { Children = { ring, again } } };
        var under = Kit.Text("", 11, "FgMuted");
        var chip = Shape(u.Name, image, new AttachmentPicture(u, image ? 64 : 38, image ? 10 : 8), veil, under, () => _ = tray.RetryAsync(u), () => tray.Remove(u), out var face);
        void Say()
        {
            var percent = (int)(u.Progress * 100);
            veil.Background = u.Failed ? Tokens.Fixed(0xFF0000, 0.35) : Tokens.Fixed(0, 0.38);
            ring.Shown(!u.Failed);
            again.Shown(u.Failed);
            ring.IsIndeterminate = u.Progress <= 0.02;
            if (!ring.IsIndeterminate) ring.Value = u.Progress;
            under.Text = u.Failed ? Texts.Attach_FailedShort : u.Progress > 0.02 ? Texts.Attach_Percent.Fill(("percent", percent)) : Texts.Attach_Uploading;
            under.Foreground = Tokens.Brush(u.Failed ? "Removed" : "FgMuted");
            face.BorderBrush = Tokens.Brush(u.Failed ? "Removed" : "Border");
            face.Tip(u.Failed ? Texts.Attach_FailedTip : Texts.Attach_UploadingName.Fill(("name", u.Name)))
                .Named(u.Failed ? Texts.Attach_Retry.Fill(("name", u.Name)) : Texts.Attach_UploadingPercent.Fill(("name", u.Name), ("percent", percent)), "fd.composer.attach.upload");
        }
        rings[u] = Say;
        Say();
        return chip;
    }

    private Grid Done(TurnAttachment a, bool justSent)
    {
        var image = Rust.AttachmentLook(a.filename, a.mime).kind == AttachmentKind.Image;
        Border? veil = null;
        if (justSent)
        {
            veil = new Border { CornerRadius = new CornerRadius(image ? 10 : 8), Background = Tokens.Fixed(0, 0.22), Child = Kit.Icon(AppIcon.CheckCircle, image ? 22 : 19, "Done").With(i => { i.IconVariant = FluentIcons.Common.IconVariant.Filled; i.HorizontalAlignment = HorizontalAlignment.Center; }) };
            var timer = DispatcherQueue.CreateTimer();
            timer.Interval = TimeSpan.FromSeconds(1.3);
            timer.IsRepeating = false;
            timer.Tick += (_, _) => { if (Motion.Reduced) veil.Shown(false); else Motion.To(veil, "Opacity", 0, TimeSpan.FromMilliseconds(450)); veil.IsHitTestVisible = false; };
            timer.Start();
        }
        void Open() => _ = AttachmentFiles.OpenAsync(services, tray, a);
        var chip = Shape(a.filename, image, new AttachmentPicture(services, tray, a, image ? 64 : 38, image ? 10 : 8), veil, Kit.Text(Badge(a.filename, a.mime, (long)a.sizeBytes), 11, "FgMuted"), Open, () => tray.Remove(a), out var face);
        face.Tip(a.filename).Named(Texts.Attach_Preview.Fill(("name", a.filename)), "fd.composer.attach.file");
        chip.ContextRequested += (_, e) =>
        {
            ChatMenuFlyout.Show(chip, [new ChatMenuItem(Texts.Attach_PreviewMenu, "Eye", Open), new ChatMenuItem(Texts.Attach_RemoveMenu, "Delete", () => tray.Remove(a)) { Destructive = true }], e.TryGetPosition(chip, out var p) ? p : null);
            e.Handled = true;
        };
        return chip;
    }
}
