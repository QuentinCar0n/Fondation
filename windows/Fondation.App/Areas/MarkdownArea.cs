using Fondation.App.Conversation;
using Fondation.App.Markdown;
using Fondation.App.Navigation;
using Microsoft.UI.Xaml;

namespace Fondation.App.Areas;

/// <summary>Texts of the assistant, code, tables, images, documents, cards of MCP and of the machine. Parity list: <c>mac/markdown.md</c>.</summary>
internal static class MarkdownArea
{
    public static void Register(AppRegistry app)
    {
        app.Overlay(new(MermaidView.Zoom, OverlayFrame.Dialog, (s, source) => new MermaidSheet(s, (string)source!)));
        app.Overlay(new(MediaViewer.Id, OverlayFrame.Dialog, (s, ask) => new MediaViewer(s, (MediaViewer.Ask)ask!)));
        app.Overlay(new(HtmlBlock.FullScreen, OverlayFrame.Sheet, (s, page) => HtmlBlock.Sheet(s, (HtmlBlock.Page)page!)));
        app.Overlay(new(McpAppFrame.FullScreen, OverlayFrame.Sheet, (_, frame) => (UIElement)frame!));
#if DEBUG
        if (Pages.DocumentsPage.Folder is not null) app.Page(new("gallery", "Documents", (s, _) => new Pages.DocumentsPage(s)));
#endif
        app.Services.Prefs.Changed += key => { if (MarkdownView.Settings.Contains(key)) app.Services.Post(MarkdownView.Forget); };
    }
}
