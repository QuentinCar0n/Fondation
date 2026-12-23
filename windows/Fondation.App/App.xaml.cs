using Fondation.App.Core;
using Fondation.App.Daemon;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;

namespace Fondation.App;

/// <summary>What the windows and the pages share.</summary>
public sealed class AppServices(SettingsStore settings, ThemeService theme, AppSession session, ShellViewModel shell)
{
    private SettingsWindow? settingsWindow;

    public SettingsStore Settings => settings;
    public ThemeService Theme => theme;
    public AppSession Session => session;
    public ShellViewModel Shell => shell;

    /// <summary>Opens the settings, or brings their window to the front.</summary>
    public void ShowSettings()
    {
        if (settingsWindow is null)
        {
            settingsWindow = new SettingsWindow(this);
            settingsWindow.Closed += (_, _) => settingsWindow = null;
        }
        settingsWindow.Activate();
    }

    public void CloseSettings() => settingsWindow?.Close();
}

public partial class App : Application
{
    private readonly AppInstance instance;
    private readonly AppLog log = new(AppPaths.Log);
    private MainWindow? window;

    public App(AppInstance instance)
    {
        this.instance = instance;
        InitializeComponent();
        UnhandledException += (_, e) => log.Write($"unhandled: {e.Exception}");
    }

    protected override async void OnLaunched(LaunchActivatedEventArgs args)
    {
        var ui = DispatcherQueue.GetForCurrentThread();
        var settings = new SettingsStore(AppPaths.Settings, log.Write);
        // It opens the cache on the disk.
        var core = await Task.Run(() => new CoreClient(AppPaths.Core, AppPaths.Secrets, log.Write));
        var supervisor = new DaemonSupervisor(
            new DaemonHost(), () => settings.Current.DaemonPort, port => settings.Update(s => s with { DaemonPort = port }), log.Write);
        var session = new AppSession(core, supervisor, log.Write);
        var shell = new ShellViewModel(core, session, settings, a => ui.TryEnqueue(() => a()), log.Write);
        var services = new AppServices(settings, new ThemeService(settings), session, shell);

        window = new MainWindow(services);
        window.Closed += (_, _) =>
        {
            services.CloseSettings();
            session.Dispose();
        };
        instance.Activated += (_, _) => ui.TryEnqueue(window.ShowInFront);
        window.Activate();
        session.Start();
    }
}
