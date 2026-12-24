using Fondation.App.Areas;
using Fondation.App.Core;
using Fondation.App.Daemon;
using Fondation.App.Platform;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;

namespace Fondation.App;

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
        // A call that nobody waits for fails in silence otherwise.
        TaskScheduler.UnobservedTaskException += (_, e) => log.Write($"unobserved: {e.Exception}");
    }

    protected override async void OnLaunched(Microsoft.UI.Xaml.LaunchActivatedEventArgs args)
    {
        var ui = DispatcherQueue.GetForCurrentThread();
        var ended = false;
        // Nothing is drawn in a window that is gone.
        void Post(Action act) { if (ended) return; if (ui.HasThreadAccess) act(); else ui.TryEnqueue(() => { if (!ended) act(); }); }
        var settings = new SettingsStore(AppPaths.Settings, log.Write);
        // They open their files on the disk.
        var (core, prefs) = await Task.Run(() => (new CoreClient(AppPaths.Core, AppPaths.Secrets, log.Write), new Prefs(AppPaths.Core, log.Write)));
        var supervisor = new DaemonSupervisor(
            new DaemonHost(), () => settings.Current.DaemonPort, port => settings.Update(s => s with { DaemonPort = port }), log.Write);
        var session = new AppSession(core, supervisor, log.Write);
        var platform = new WindowsPlatform(log.Write);
        var services = new AppServices(core, session, settings, prefs, platform, Post, log.Write);
        AreaList.Register(services.Registry);
        Speak(prefs.Text("pref.language"));

        UnhandledException += (_, e) => SettingsPages.CrashLog.Save(e.Exception);
        AppDomain.CurrentDomain.UnhandledException += (_, e) => { if (e.ExceptionObject is Exception x) SettingsPages.CrashLog.Save(x); };
        _ = SettingsPages.CrashLog.UploadAsync(services, TimeSpan.FromSeconds(20));
        window = new MainWindow(services);
        services.MainWindowHandle = () => WinRT.Interop.WindowNative.GetWindowHandle(window);
        services.MainRoot = () => window.Content.XamlRoot;
        services.ShowWindow = window.ShowInFront;
        services.EndApp = () => ui.TryEnqueue(window.Quit);
        services.SnapShots = new SettingsPages.SnapShots(services);
        // Later: the window must not go while it handles the key that ends it.
        platform.QuitNow = () => ui.TryEnqueue(window.Quit);
        platform.FocusPane = window.FocusPane;
        services.Commands.Handle("tray.newChat", () => { window.ShowInFront(); services.Commands.Run("chat.new"); });
        services.Commands.Handle("tray.settings", () => { window.ShowInFront(); services.Commands.Run("settings"); });
        window.Closed += (_, _) =>
        {
            ended = true;
#if DEBUG
            // What runs after this point and throws ends the app with a code and without a word: it is written here.
            AppDomain.CurrentDomain.FirstChanceException += (_, e) => log.Write($"after the end: {e.Exception.GetType().Name} {e.Exception.Message} {new System.Diagnostics.StackTrace(1)}");
#endif
            services.Quit.End();
            services.SnapShots.Dispose();
            services.End();
            services.Launch.End();
            services.CloseSurfaceWindows();
            session.Dispose();
        };
        instance.Activated += (_, e) => ui.TryEnqueue(() => { window.ShowInFront(); Follow(services, ArgumentsOf(e)); });
        window.Activated += (_, e) => services.SetInFront(e.WindowActivationState != WindowActivationState.Deactivated);
        window.Activate();
        // Settings > Security and login > Local environment: off, no daemon is started here.
        if (prefs.Bool("pref.localEnvironment")) session.Start();
        services.Start();
        Follow(services, string.Join(' ', Environment.GetCommandLineArgs().Skip(1)));
        ui.TryEnqueue(DispatcherQueuePriority.Low, () => SetJumpList());
        if (Environment.GetEnvironmentVariable("FONDATION_APP_DIR") is not { Length: > 0 }) RegisterLinks();
    }

    private static string ArgumentsOf(AppActivationArguments e) => e.Data switch
    {
        Windows.ApplicationModel.Activation.ILaunchActivatedEventArgs l => l.Arguments,
        Windows.ApplicationModel.Activation.IProtocolActivatedEventArgs p => p.Uri.AbsoluteUri,
        _ => "",
    };

    /// <summary>
    /// What the jump list, a link or a second start asks for: <c>--command chat.new</c>,
    /// <c>fondation://thread/id</c>. Other links go to the area that handles <c>link:</c>.
    /// </summary>
    private static void Follow(AppServices services, string arguments)
    {
        foreach (var part in arguments.Split(' ', StringSplitOptions.RemoveEmptyEntries).Select(p => p.Trim('"')))
        {
            if (!part.StartsWith("fondation:", StringComparison.OrdinalIgnoreCase) || !Uri.TryCreate(part, UriKind.Absolute, out var link)) continue;
            if (link.Host == "thread" && link.AbsolutePath.Trim('/') is { Length: > 0 } id) services.Shell.Open(Uri.UnescapeDataString(id));
            else if (link.Host == "settings") services.OpenSettings(Uri.UnescapeDataString(link.AbsolutePath.Trim('/')));
            else services.Commands.Run("link:" + link.AbsoluteUri);
            return;
        }
        // Only what the jump list offers: a link of a web page must not run any command.
        var words = arguments.Split(' ', StringSplitOptions.RemoveEmptyEntries).Select(p => p.Trim('"')).ToList();
        if (words.IndexOf("--command") is >= 0 and var at && at + 1 < words.Count && words[at + 1] is "chat.new" or "settings") services.Commands.Run(words[at + 1]);
    }

    /// <summary>
    /// Settings > General > Language: the texts of Windows inside the app (dialogs, menus of the fields) take it before
    /// the first window. The texts of the app are in English only.
    /// </summary>
    private void Speak(string language)
    {
        // Windows does not keep it for an app without a package, and refuses "": without a choice there is nothing to set.
        if (language is not ("en" or "fr")) return;
        try
        {
            Microsoft.Windows.Globalization.ApplicationLanguages.PrimaryLanguageOverride = language;
            System.Globalization.CultureInfo.DefaultThreadCurrentUICulture = System.Globalization.CultureInfo.CurrentUICulture = new(language);
        }
        catch (Exception e) when (e is System.Runtime.InteropServices.COMException or ArgumentException or InvalidOperationException) { log.Write($"language: {e.Message}"); }
    }

    private void SetJumpList()
    {
        try { JumpList.Set(Environment.ProcessPath!, [(Texts.Menu_NewChat, "chat.new"), (Texts.Shell_Settings, "settings")]); }
        catch (Exception e) when (e is System.Runtime.InteropServices.COMException or InvalidCastException or UnauthorizedAccessException) { log.Write($"jump list: {e.Message}"); }
    }

    /// <summary>The links <c>fondation://</c> of this account open this app.</summary>
    private void RegisterLinks()
    {
        try { ActivationRegistrationManager.RegisterForProtocolActivation("fondation", "", "Fondation", Environment.ProcessPath!); }
        catch (Exception e) when (e is System.Runtime.InteropServices.COMException or UnauthorizedAccessException) { log.Write($"links: {e.Message}"); }
    }
}
