using Fondation.App.Controls;
using Fondation.App.Platform;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using uniffi.fondation_client_core;

namespace Fondation.App.Markdown;

/// <summary>The menu of a link to a file and of an image, and what each line does (MarkdownLinkActions.swift).</summary>
internal static class LinkMenus
{
    /// <summary>
    /// The menu of a text: that of the file link under the pointer (or that the selection is in, from the
    /// keyboard), else Copy for a selection. Without either, the menu of the message.
    /// </summary>
    public static void Follow(SelectableText text, MarkdownContext c)
    {
        text.View.ContextRequested += (_, e) =>
        {
            var pointed = e.TryGetPosition(text.View, out var at);
            var link = pointed ? text.LinkAt(at) : text.LinkOfSelection();
            if (link?.target is MarkdownLinkTarget.File file)
            {
                e.Handled = true;
                Show(Rust.MarkdownLinkMenu(link, null), file.path, c, text.View, pointed ? at : null);
                return;
            }
            if (text.View.SelectedText.Length == 0) return;
            e.Handled = true;
            var menu = new MenuFlyout();
            var copy = new MenuFlyoutItem { Text = Texts.Message_Copy, Icon = Kit.Icon(AppIcon.Copy) };
            copy.Click += (_, _) => c.Services.Copy(c.Services.Conversation.Selection is { Length: > 0 } all ? all : text.View.SelectedText, "");
            menu.Items.Add(copy);
            menu.ShowAt(text.View, new FlyoutShowOptions { Position = pointed ? at : null });
        };
    }

    public static void Show(MarkdownLinkMenu menu, string path, MarkdownContext c, FrameworkElement at, Windows.Foundation.Point? point)
    {
        var flyout = new MenuFlyout();
        if (menu.title.Length > 0)
        {
            flyout.Items.Add(new MenuFlyoutItem { Text = menu.title, IsEnabled = false, FontSize = 12, FontWeight = FontWeights.Medium });
            flyout.Items.Add(new MenuFlyoutSeparator());
        }
        foreach (var item in menu.items)
        {
            var line = new MenuFlyoutItem { Text = item.action == MarkdownMenuAction.Reveal ? Texts.Markdown_Reveal : item.title, IsEnabled = item.enabled };
            line.Click += (_, _) => _ = RunAsync(item.action, path, c);
            flyout.Items.Add(line);
        }
        flyout.ShowAt(at, new FlyoutShowOptions { Position = point, Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft });
    }

    /// <summary>The menu of an image: <paramref name="path"/> is its file, or its address.</summary>
    public static void ShowMedia(string path, bool isFile, bool isVideo, MarkdownContext c, FrameworkElement at, Windows.Foundation.Point? point) =>
        Show(new MarkdownLinkMenu("", Rust.MarkdownMediaMenu(isFile, isVideo)), path, c, at, point);

    private static async Task RunAsync(MarkdownMenuAction action, string path, MarkdownContext c)
    {
        var s = c.Services;
        var full = FullPath(path, s);
        switch (action)
        {
            case MarkdownMenuAction.PreviewMedia: MediaViewer.Open(s, [(path, "")], 0, c.ThreadId); break;
            case MarkdownMenuAction.Open or MarkdownMenuAction.OpenInFileViewer: s.Conversation.OpenFile(path); break;
            case MarkdownMenuAction.OpenDiff: s.Conversation.OpenDiff(path); break;
            case MarkdownMenuAction.OpenInBrowser: s.Conversation.OpenInBrowser(full); break;
            case MarkdownMenuAction.Reveal: if (!WindowsFiles.Reveal(full)) Missing(s, full); break;
            case MarkdownMenuAction.Download or MarkdownMenuAction.SaveMedia: await SaveAsync(path, c); break;
            case MarkdownMenuAction.CopyRelativePath: s.Copy(Relative(path, s), ""); break;
            case MarkdownMenuAction.CopyFullPath: s.Copy(full, ""); break;
            case MarkdownMenuAction.CopyUrl: s.Copy(path, ""); break;
            case MarkdownMenuAction.CopyImage:
                var picture = await s.Conversation.Media.LoadAsync(path, c.ThreadId);
                if (picture.Data is not { } bytes || !await WindowsFiles.CopyPictureAsync(bytes)) s.Toasts.Show(ToastKind.Error, Texts.Copy_Failed, picture.Error?.message ?? Texts.Copy_FailedDetail);
                break;
        }
    }

    /// <summary>Asks for a place, then writes the file there.</summary>
    public static async Task SaveAsync(string path, MarkdownContext c)
    {
        var got = await c.Services.Conversation.Media.LoadAsync(path, c.ThreadId);
        if (got.Data is not { } bytes)
        {
            c.Services.Toasts.Show(ToastKind.Error, Texts.Markdown_SaveFailed, got.Error?.message ?? "");
            return;
        }
        await WindowsFiles.SaveAsync(c.Services, got.FileName, bytes);
    }

    private static void Missing(AppServices s, string path) => s.Toasts.Show(ToastKind.Error, Texts.Markdown_NoFile, path);

    private static string FullPath(string path, AppServices s)
    {
        var at = path.StartsWith('~') ? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) + path[1..] : path;
        return System.IO.Path.IsPathRooted(at) ? at : System.IO.Path.Combine(s.Shell.ActiveProject?.RootPath ?? "", at);
    }

    private static string Relative(string path, AppServices s)
    {
        var root = s.Shell.ActiveProject?.RootPath ?? "";
        return root.Length > 0 && FullPath(path, s).StartsWith(root, StringComparison.OrdinalIgnoreCase) ? System.IO.Path.GetRelativePath(root, FullPath(path, s)) : path;
    }
}
