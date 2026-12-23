using Fondation.App.Daemon;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.SettingsPages;

public sealed partial class GeneralPage : UserControl
{
    private readonly AppServices services;

    public GeneralPage(AppServices services)
    {
        this.services = services;
        InitializeComponent();
        Group.IsOn = services.Settings.Current.GroupByProject;
        void Changed(DaemonStatus _) => DispatcherQueue.TryEnqueue(ShowDaemon);
        Loaded += (_, _) => services.Session.Supervisor.StatusChanged += Changed;
        Unloaded += (_, _) => services.Session.Supervisor.StatusChanged -= Changed;
        ShowDaemon();
    }

    private void ShowDaemon()
    {
        DaemonRow.Detail = services.Session.Supervisor.Status.Detail;
        FolderRow.Detail = services.Session.Supervisor.DataDirectory;
    }

    private void OnGroup(object sender, RoutedEventArgs e)
    {
        services.Settings.Update(s => s with { GroupByProject = Group.IsOn });
        services.Shell.Sidebar.Refresh();
    }

    private void OnRetry(object sender, RoutedEventArgs e) => services.Session.Retry();
}
