using Fondation.App.Navigation;
using Fondation.App.Shell;

namespace Fondation.App.Areas;

/// <summary>The health page. Parity list: <c>mac/health.md</c>.</summary>
internal static class HealthArea
{
    public static void Register(AppRegistry app)
    {
        app.Page(new(PageIds.Health, Texts.Palette_Health, (_, _) => new Placeholder(Texts.Palette_Health)));
    }
}
