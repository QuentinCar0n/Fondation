using System.Text.Json;
using Fondation.App.Controls;
using Fondation.App.Settings;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.SettingsPages;

/// <summary>
/// Settings > Worktrees (WorktreesSettingsPage). The daemon reads these values when it makes a worktree. The
/// rules of clean up that the Mac hides, since nothing reads them, are not here.
/// </summary>
public sealed partial class WorktreesPage : UserControl
{
    private const string UsualPrefix = "fondation/";

    public WorktreesPage(AppServices services)
    {
        IsTabStop = false;
        var rows = new Rows(services);
        Content = rows.Scoped(() =>
        {
            ScopedValue Value(string name, string usual, bool machineOnly = false) => new ScopedValue(services, name, usual, machineOnly).With(v => _ = v.LoadAsync());
            var location = Value("worktreeLocation", "\"\"", machineOnly: true);
            var remote = Value("worktreeFromRemote", "true");
            var prefix = Value("branchNamePrefix", $"\"{UsualPrefix}\"");
            // The file of the repository says it when nobody chose.
            var project = services.Core.Shell?.Projects.FirstOrDefault(p => p.Id == services.Scope.Project);
            var file = ProjectFile.Read(project is null ? null : project with { RootPath = Checkouts.Chosen(services.Prefs, project.Id) ?? project.RootPath }, "worktreeSubmodules") is { ValueKind: JsonValueKind.String } s ? s.GetString()! : "recursive";
            var submodules = Value("worktreeSubmodules", JsonSerializer.Serialize(file));

            Source<string> Words(ScopedValue v) => rows.Machine(v).As(j => ScopedValue.Read(j, ""), t => JsonSerializer.Serialize(t));
            var (place, start) = (Words(location), Words(prefix));
            var modules = Words(submodules) with { Changed = () => services.Scope.IsAll && submodules.Text != "recursive", Reset = () => _ = submodules.SetTextAsync("recursive") };
            start = start with { Changed = () => prefix.Text != UsualPrefix, Reset = () => _ = prefix.SetTextAsync(UsualPrefix) };

            var days = rows.Daemon("worktree_cleanup_after_days", 14);
            return Kit.Column(0, rows.ScopeBar("worktrees"), new PolicyNote(services, "worktreeLayoutCommands"),
                new SettingsSection(Texts.Work_Creation)
                {
                    new SettingsRow(Texts.Work_Location, Texts.Work_LocationDetail, Rows.Live(place, (v, set) => ThreadsPage.FolderField(services, v, Texts.Work_Default, set, Texts.Work_Location, 176,
                        v.Length == 0 ? null : SoftButton.OfIcon(AppIcon.Reset, Texts.Work_LocationReset, () => _ = location.SetTextAsync(""), 24, 12, "SettingsMuted")))),
                    rows.Switch(rows.Machine(remote).As(j => j == "true", on => on ? "true" : "false"), Texts.Work_Remote, Texts.Work_RemoteDetail, Texts.Work_RemoteLabel, extra: new InheritanceMark(services, remote)),
                    SettingsStackRow.Advanced(rows.Pick(modules, Texts.Work_Submodules, Texts.Work_SubmodulesDetail,
                        [new("recursive", Texts.Work_Recursive), new("top-level", Texts.Work_TopLevel), new("none", Texts.Work_Skip)], reset: Texts.Work_SubmodulesReset, width: 160, extra: new InheritanceMark(services, submodules, "worktreeSubmodules"))),
                },
                new SettingsSection(Texts.Work_Branches)
                {
                    rows.Row(start, Texts.Work_Prefix, Texts.Work_PrefixDetail, Rows.Live(start, (v, set) => Fields.Text(v, Texts.Work_NoPrefix, 176, label: Texts.Work_Prefix).Commit(set).Id("fd.settings.worktrees.prefix")), Texts.Work_PrefixReset, new InheritanceMark(services, prefix)),
                },
                !services.Scope.IsAll ? null : new SettingsSection(Texts.Work_Cleanup)
                {
                    DaysRow(days, Texts.Work_Inactive, Texts.Work_InactiveDetail, 14, Texts.Work_Inactive),
                });
        });
    }

    /// <summary>A number of days with its switch; 0 is off.</summary>
    internal static SettingsRow DaysRow(Source<int> days, string title, string detail, int usual, string label) => new(title, detail, Rows.Live(days, (v, set) => Kit.Row(10,
        v > 0 ? Fields.Stepper(v, 1, 365, set, label, Texts.Work_Days) : Kit.Text(Texts.Work_Off, 14, "SettingsMuted"),
        // The other half of the row changes with it: the value goes through the source, which draws both.
        Fields.Switch(v > 0, on => days.Set(on ? usual : 0), title))));
}
