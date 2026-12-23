using Fondation.App.Controls;
using Fondation.App.Daemon;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.SettingsPages;

/// <summary>
/// The parts of Settings > Appearance that are of the design list: mode, theme, accents, working indicator,
/// simple or advanced. The area settings-general builds the whole page around them.
/// </summary>
public sealed partial class AppearancePieces : UserControl
{
    public AppearancePieces(AppServices services)
    {
        IsTabStop = false;
        var prefs = services.Prefs;
        void Push() => _ = services.PushThemeAsync();
        var editor = new ContentPresenter { HorizontalAlignment = HorizontalAlignment.Center };
        void Edit(string? name) => editor.Content = new ThemeEditor(prefs, name, () => editor.Content = null);
        var mode = new Segmented([.. AppModel.Appearances.Select(a => (a.Id, a.Title))], services.Daemon.Theme, v => _ = services.Daemon.SetAsync("theme", v), Texts.Palette_Appearance).Id("fd.settings.mode");
        void Follow() => mode.Value = services.Daemon.Theme;
        this.While(() => services.Daemon.Changed += Follow, () => services.Daemon.Changed -= Follow);
        Content = Kit.Column(0,
            new SettingsSection
            {
                new SettingsRow(Texts.Appearance_ColorScheme, "", mode),
                new SettingsRow(Texts.Settings_ShowAdvanced, Texts.Settings_ShowAdvancedDetail, Fields.Switch(Rust.IsAdvancedMode(prefs.State), v => prefs.Set(SettingsNavViewModel.ModeKey, v ? "advanced" : "simple")).Id("fd.settings.advanced")),
                new SettingsRow(Texts.Appearance_Folders, Texts.Appearance_FoldersDetail, Fields.Switch(prefs.Bool(SidebarViewModel.FoldersKey), v => { prefs.Set(SidebarViewModel.FoldersKey, v); services.Shell.Sidebar.Refresh(); }).Id("fd.settings.group")),
            },
            new ThemePicker(prefs, Push),
            new SettingsSection(Texts.Editor_Colors, accessory: SoftButton.Action(Texts.Editor_Create, () => Edit(null), height: 24, icon: AppIcon.Add).Id("fd.settings.createTheme"))
            {
                AccentCard.All(prefs, Edit).Pad(12, 12, 12, 12),
            },
            editor,
            new IndicatorPicker(prefs, Push));
    }
}

/// <summary>The daemon of this PC: its state, its folder, and a new try.</summary>
public sealed partial class DaemonPieces : UserControl
{
    public DaemonPieces(AppServices services)
    {
        IsTabStop = false;
        var supervisor = services.Session.Supervisor;
        var state = new SettingsRow("fondationd", supervisor.Status.Detail, SoftButton.Action(Texts.Daemon_Restart, services.Session.Retry)).Id("fd.settings.daemon");
        void Changed(DaemonStatus s) => DispatcherQueue.TryEnqueue(() => state.Detail = s.Detail);
        this.While(() => { supervisor.StatusChanged += Changed; state.Detail = supervisor.Status.Detail; }, () => supervisor.StatusChanged -= Changed);
        Content = new SettingsSection(Texts.Daemon_ThisPc)
        {
            state,
            new SettingsRow(Texts.Daemon_Folder, supervisor.DataDirectory, SoftButton.Action(Texts.Panel_OpenFolder, () => services.OpenFile(supervisor.DataDirectory))),
        };
    }
}
