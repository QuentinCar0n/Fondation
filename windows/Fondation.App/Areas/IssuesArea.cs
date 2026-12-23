using Fondation.App.Navigation;
using Fondation.App.Shell;

namespace Fondation.App.Areas;

/// <summary>The issues and the map of the linked machines. Parity list: <c>mac/issues.md</c>.</summary>
internal static class IssuesArea
{
    public static void Register(AppRegistry app)
    {
        app.Page(new(PageIds.Issues, Texts.Palette_Issues, (_, _) => new Placeholder(Texts.Palette_Issues)));
    }
}
