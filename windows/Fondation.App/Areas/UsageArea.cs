using Fondation.App.Navigation;
using Fondation.App.Shell;

namespace Fondation.App.Areas;

/// <summary>The usage page, the account bar, the rings of the limits. Parity list: <c>mac/usage.md</c>.</summary>
internal static class UsageArea
{
    public static void Register(AppRegistry app)
    {
        app.Overlay(new(OverlayIds.Usage, OverlayFrame.Sheet, (_, _) => new SheetPlaceholder(Texts.Palette_Usage)));
    }
}
