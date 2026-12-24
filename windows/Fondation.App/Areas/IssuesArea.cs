using Fondation.App.GitViews;
using Fondation.App.Issues;
using Fondation.App.IssueViews;
using Fondation.App.Navigation;
using Fondation.App.Shell;

namespace Fondation.App.Areas;

/// <summary>The issues and the map of the linked machines. Parity list: <c>mac/issues.md</c>.</summary>
internal static class IssuesArea
{
    public static void Register(AppRegistry app)
    {
        var s = app.Services;
        var forge = s.Git!.Forge;
        var list = new IssueList(s, forge);
        app.Page(new(PageIds.Issues, Texts.Palette_Issues, (x, _) => new IssuesPageView(x, forge, list)));
        ForgeRoute.Issue = number =>
        {
            s.Shell.ShowPage(PageIds.Issues);
            list.Ask(number);
        };
        app.Overlay(new(LinkSheetView.Id, OverlayFrame.Dialog, (_, a) => new LinkSheetView((LinkSheetModel)a!, () => s.Shell.Overlays.Close(LinkSheetView.Id))));
#if DEBUG
        // Until the page Environments of the settings holds the map: Ctrl+Shift+F7.
        app.Overlay(new("debug.linkMap", OverlayFrame.Sheet, (x, _) => new Microsoft.UI.Xaml.Controls.ScrollViewer { Content = new LinkMapView(x, new LinkMapModel(x)), Padding = new(24) }));
        s.Commands.Handle("debug.linkMap", () => s.Shell.Overlays.Toggle("debug.linkMap"));
#endif
    }
}
