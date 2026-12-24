using Fondation.App.Controls;
using Fondation.App.Shell;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.SettingsPages;

/// <summary>Settings > General (GeneralSettingsPage). The simple interface has Confirmations with one switch, and Display.</summary>
public sealed partial class GeneralPage : UserControl
{
    private const string Pulls = "pref.nav.prs", Issues = "pref.nav.issues", Archive = "pref.confirmArchive", Delete = "pref.confirmDelete";

    public GeneralPage(AppServices services)
    {
        IsTabStop = false;
        var rows = new Rows(services);
        Content = Kit.Column(0,
            !rows.Advanced ? null : new SettingsSection(Texts.General_Sidebar)
            {
                new SettingsRow(Texts.General_Navigation, Texts.General_NavigationDetail, Navigation(services, rows)),
                rows.Switch("pref.labs.boringSidebar", Texts.General_Grouping, Texts.General_GroupingDetail, reset: Texts.General_GroupingReset),
                rows.Pick("pref.projectOrder", Texts.General_Order, Texts.General_OrderDetail,
                    [new("updated_at", Texts.General_OrderUpdated), new("created_at", Texts.General_OrderCreated), new("manual", Texts.General_OrderManual)]),
                rows.Switch("pref.workingSection", Texts.General_Working, Texts.General_WorkingDetail, reset: Texts.General_WorkingReset),
            },
            Confirmations(rows),
            new SettingsSection(Texts.General_Display)
            {
                rows.Pick("pref.language", Texts.General_Language, Texts.General_LanguageDetail,
                    [new("system", Texts.General_SystemDefault), new("en", Texts.General_English), new("fr", Texts.General_French)]),
                rows.Pick("pref.timeFormat", Texts.General_Time, Texts.General_TimeDetail,
                    [new("locale", Texts.General_SystemDefault), new("12h", Texts.General_Time12), new("24h", Texts.General_Time24)], Texts.General_TimeName),
            });
    }

    private static SettingsSection Confirmations(Rows rows)
    {
        var section = new SettingsSection(Texts.General_Confirmations);
        if (!rows.Advanced)
        {
            Source<bool> archive = rows.Bool(Archive), delete = rows.Bool(Delete);
            // On when either is on; it writes both.
            var both = new Source<bool>(() => archive.Get() || delete.Get(), v => { archive.Set(v); delete.Set(v); }, (e, act) => { archive.Follow(e, act); delete.Follow(e, act); });
            section.Add(rows.Switch(both, Texts.General_Ask, Texts.General_AskDetail));
            return section;
        }
        section.Add(rows.Switch("pref.confirmUnpin", Texts.General_Unpin, Texts.General_UnpinDetail, Texts.General_UnpinName));
        section.Add(rows.Switch(Archive, Texts.General_Archive, Texts.General_ArchiveDetail, Texts.General_ArchiveName));
        section.Add(rows.Switch(Delete, Texts.General_Delete, Texts.General_DeleteDetail, Texts.General_DeleteName));
        section.Add(rows.Switch("pref.confirmTerminalClose", Texts.General_Terminal, Texts.General_TerminalDetail, Texts.General_TerminalName));
        section.Add(rows.Pick(QuitGuard.Key, Texts.General_Quit, Texts.General_QuitDetail,
            [new("direct", Texts.General_QuitDirect), new("hold", Texts.General_QuitHold), new("double-click", Texts.General_QuitDouble)], Texts.General_QuitName, Texts.General_QuitReset, 160));
        return section;
    }

    private static Border Navigation(AppServices services, Rows rows)
    {
        Source<bool> pulls = rows.Bool(Pulls), issues = rows.Bool(Issues);
        var count = new Source<(bool, bool)>(() => (pulls.Get(), issues.Get()), _ => { }, (e, act) => { pulls.Follow(e, act); issues.Follow(e, act); });
        return Rows.Live(count, (_, _) =>
        {
            var n = (pulls.Get() ? 1 : 0) + (issues.Get() ? 1 : 0);
            var button = Fields.Dropdown(Kit.Text(Texts.General_NavigationCount.Fill(("n", n)), 14, "SettingsStrong"), Texts.General_NavigationName.Fill(("n", n)));
            button.Click += (_, _) =>
            {
                ToggleMenuFlyoutItem Item(string title, Source<bool> of)
                {
                    var item = new ToggleMenuFlyoutItem { Text = title, IsChecked = of.Get() };
                    item.Click += (_, _) => of.Set(item.IsChecked);
                    return item;
                }
                var all = new MenuFlyoutItem { Text = Texts.General_ShowAll };
                all.Click += (_, _) => { pulls.Set(true); issues.Set(true); };
                new MenuFlyout { Items = { Item(Texts.General_PullRequests, pulls), Item(Texts.General_Issues, issues), new MenuFlyoutSeparator(), all } }.ShowAt(button);
            };
            return button.Id("fd.settings.navigation");
        });
    }
}
