using Fondation.App.Controls;
using Fondation.App.Daemon;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.SettingsPages;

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
