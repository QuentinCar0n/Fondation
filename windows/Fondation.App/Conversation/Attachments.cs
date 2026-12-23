using Fondation.App.Controls;
using Fondation.App.Markdown;
using Fondation.App.Navigation;
using Fondation.App.Platform;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using uniffi.fondation_client_core;

namespace Fondation.App.Conversation;

/// <summary>The files under a message (TimelineMessageAttachments.swift): the images as small pictures, the others as cards.</summary>
internal static class Attachments
{
    /// <summary>Address of a file of the daemon; the viewer and the store of the images read it as any other.</summary>
    private static string Route(TimelineAsset a) => "/api/assets/" + a.hashBlake3;

    public static FrameworkElement Of(List<TimelineAttachment> all, RowContext context)
    {
        var images = all.Where(a => a.isImage).ToList();
        var row = images.Count == 0 ? null : new WrapRow(6) { HorizontalAlignment = HorizontalAlignment.Right }.Fill(images.Select(a => (UIElement)Thumbnail(a, context)));
        return Kit.Column(6, [row, .. all.Where(a => !a.isImage).Select(a => Card(a, context))]).With(c => c.HorizontalAlignment = HorizontalAlignment.Right);
    }

    private static SoftButton Thumbnail(TimelineAttachment a, RowContext context)
    {
        var button = new SoftButton
        {
            Width = 64, Height = 64, CornerRadius = new CornerRadius(12), BorderBrush = Tokens.Brush("TextMuted", 0.3), BorderThickness = new Thickness(1), Padding = new Thickness(0),
            Background = Tokens.Brush("TextMuted", 0.12), Content = Kit.Icon(AppIcon.Image, 18, "TextMuted"), HoverFill = Tokens.Clear,
        }.Tip(a.asset.filename).Named(a.accessibilityLabel);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetHelpText(button, Texts.Message_Preview.Fill(("name", a.asset.filename)));
        byte[]? data = null;
        button.Loaded += async (_, _) =>
        {
            if (data is not null) return;
            data = await ReadAsync(a.asset, context.Services);
            if (data is not null && await Pictures.OfAsync(data, 256) is { } picture) button.Content = new Image { Source = picture.Source, Stretch = Stretch.UniformToFill, Width = 64, Height = 64 };
        };
        return button.Does(() => _ = PreviewAsync(a, context));
    }

    private static Border Card(TimelineAttachment a, RowContext context)
    {
        var name = a.asset.filename;
        var look = Rust.AttachmentLook(name, a.asset.mime);
        var tile = new Border { Width = 30, Height = 30, CornerRadius = new CornerRadius(8), Background = Tokens.Fixed(look.tint, 0.16), Child = Rows.Symbol(look.symbol, 15, "Text").With(i => i.Foreground = Tokens.Fixed(look.tint)) };
        var title = new SoftButton
        {
            HoverFill = Tokens.Clear, Padding = new Thickness(0), HorizontalAlignment = HorizontalAlignment.Left, Content = Kit.Text(Middle(name, 40), 12, "Text"),
        }.Tip(name).Named(a.accessibilityLabel).Does(() => _ = PreviewAsync(a, context));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetItemStatus(title, a.value);
        var download = SoftButton.OfIcon(AppIcon.Download, Texts.Message_Download, null, 20, 12, "TextMuted").Named(Texts.Message_DownloadName.Fill(("name", name)));
        download.Click += async (_, _) =>
        {
            download.IsEnabled = false;
            var data = await ReadAsync(a.asset, context.Services);
            var saved = data is null ? null : await WindowsFiles.DownloadAsync(name, data);
            download.IsEnabled = true;
            if (saved is null) { context.Services.Toasts.Show(ToastKind.Error, Texts.Message_DownloadFailed.Fill(("name", name))); return; }
            ((RoleIcon)download.Content).Role = AppIcon.Check;
            download.Tip(Texts.Message_Downloaded).Named(Texts.Message_DownloadedName.Fill(("name", name)));
        };
        // "PDF, 1.2 MB" is what is read; "PDF · 1.2 MB" what is seen.
        return Kit.Box(Kit.Row(8, tile, Kit.Column(1, title, Kit.Text(a.value.Replace(", ", " · "), 11, "TextMuted")).With(p => p.VerticalAlignment = VerticalAlignment.Center), download),
            "WarmCard", "SurfaceBorder", 12, new Thickness(6, 6, 8, 6)).With(b => b.HorizontalAlignment = HorizontalAlignment.Right);
    }

    private static string Middle(string text, int most) => text.Length <= most ? text : $"{text[..(most / 2 - 1)]}…{text[^(most / 2)..]}";

    private static async Task<byte[]?> ReadAsync(TimelineAsset asset, AppServices services) =>
        await services.Conversation.Source.BytesAsync(Route(asset)) is ( >= 200 and < 300, var body, _) ? body : null;

    /// <summary>An image in the viewer; another file with the program Windows has for it.</summary>
    private static async Task PreviewAsync(TimelineAttachment a, RowContext context)
    {
        var data = await ReadAsync(a.asset, context.Services);
        if (data is null) { context.Services.Toasts.Show(ToastKind.Error, Texts.Message_OpenFailed, Texts.Message_OpenFailedDetail); return; }
        // Only the last part of the name, in a folder of its own: the file keeps its name.
        var folder = Directory.CreateTempSubdirectory("fondation-attachment-").FullName;
        var path = Path.Combine(folder, Path.GetFileName(a.asset.filename) is { Length: > 0 } name ? string.Concat(name.Split(Path.GetInvalidFileNameChars())) : "file");
        try { await File.WriteAllBytesAsync(path, data); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { context.Services.Toasts.Show(ToastKind.Error, Texts.Message_OpenFailed, e.Message); return; }
        if (a.isImage) MediaViewer.Open(context.Services, [(path, a.asset.filename)], 0, context.ThreadId);
        // A program that came in a message is shown in its folder, never started.
        else if (Runs(path) || !context.Services.OpenFile(path)) WindowsFiles.Reveal(path);
    }

    private static readonly HashSet<string> Programs = new(StringComparer.OrdinalIgnoreCase)
    {
        ".exe", ".com", ".scr", ".pif", ".bat", ".cmd", ".ps1", ".psm1", ".vbs", ".vbe", ".js", ".jse", ".wsf", ".wsh", ".hta", ".msi", ".msp", ".msc", ".cpl", ".jar", ".reg", ".lnk", ".url", ".inf",
        ".scf", ".appx", ".msix", ".appinstaller", ".chm", ".py", ".pyw", ".sh", ".application", ".gadget", ".iso", ".img", ".vhd", ".vhdx", ".settingcontent-ms", ".library-ms", ".search-ms", ".xll", ".ade", ".adp",
        ".mde", ".ws", ".sct", ".wsc", ".diagcab", ".theme", ".themepack", ".website", ".rdp", ".jnlp", ".docm", ".xlsm", ".pptm",
    };

    private static bool Runs(string path) => Programs.Contains(Path.GetExtension(path).TrimEnd(' ', '.'));
}
