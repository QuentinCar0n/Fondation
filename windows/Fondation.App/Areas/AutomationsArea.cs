using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Shell;

namespace Fondation.App.Areas;

/// <summary>Automations, schedules, workflows. Parity list: <c>mac/automations.md</c>.</summary>
internal static class AutomationsArea
{
    public static void Register(AppRegistry app)
    {
        app.Page(new(PageIds.Automation, "Automation", (_, _) => new EmptyState(Texts.Shell_AutomationsOff, Texts.Shell_AutomationsOffDetail, AppIcon.Clock)));
        app.Page(new(PageIds.Workflows, Texts.Palette_Workflows, (_, _) => new Placeholder(Texts.Palette_Workflows)));
    }
}
