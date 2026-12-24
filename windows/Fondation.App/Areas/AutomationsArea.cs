using Fondation.App.Automations;
using Fondation.App.AutomationViews;
using Fondation.App.Navigation;
using Fondation.App.Shell;

namespace Fondation.App.Areas;

/// <summary>Automations, schedules, workflows. Parity list: <c>mac/automations.md</c>.</summary>
internal static class AutomationsArea
{
    public static void Register(AppRegistry app)
    {
        var s = app.Services;
        var nights = s.Automations = new AutomationsModel(s, (id, title, body, open) => s.Notices?.Announce(id, title, body, false, open));
        app.Fill(Slot.SidebarList, 40, x => new SidebarSection(x, nights));
        app.Overlay(new(TemplateGallery.Id, OverlayFrame.Dialog, (x, _) => new TemplateGallery(x, nights)));
        app.Overlay(new(ReportSheet.Id, OverlayFrame.Sheet, (x, page) => ReportSheet.Make(x, (ReportSheet.Page)page!)));
        app.Page(new(PageIds.Automation, Texts.Automation_Title, (x, id) => new AutomationPageView(x, nights, id ?? "")));

        app.SettingsPage("scheduled-tasks", x => new SchedulesPage(x));

        var workflows = s.Workflows = new WorkflowsModel(s);
        app.Page(new(PageIds.Workflows, Texts.Palette_Workflows, (x, _) => new WorkflowsPage(x, workflows)));
    }
}
