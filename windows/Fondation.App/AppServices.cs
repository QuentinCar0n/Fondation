using Fondation.App.Commands;
using Fondation.App.Core;
using Fondation.App.Navigation;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Fondation.App.Theme;

namespace Fondation.App;

/// <summary>What the views and the areas share: the model, the theme, the registry, the windows.</summary>
public sealed class AppServices : AppModel
{
    private readonly Dictionary<string, SurfaceWindow> surfaces = [];

    public AppServices(ICoreClient core, AppSession session, SettingsStore settings, Prefs prefs, IPlatform platform, Action<Action> post, Action<string> log)
        : base(core, session, settings, prefs, AppPaths.Keybindings, platform, post, log)
    {
        Providers = new ProviderBook(core, post);
        Theme = new ThemeService(prefs, Daemon, post);
        Registry = new AppRegistry(this);
        Controls.Glass.Opacity = prefs.Number("pref.appearance.glassOpacity", 80);
        prefs.Changed += key => { if (key == "pref.appearance.glassOpacity") post(() => Controls.Glass.Opacity = prefs.Number(key, 80)); };
    }

    public ThemeService Theme { get; }


    /// <summary>The accounts and their models: menus, logos, pickers.</summary>
    public ProviderBook Providers { get; }

    /// <summary>The threads of the sidebar with what can be done to them; the area Chats makes it.</summary>
    public ChatViews.ListContext? Chats { get; set; }

    /// <summary>The message being written; the area Composer makes it.</summary>
    public Composer.ComposerViewModel? Composer { get; set; }

    /// <summary>The repository, the host, the changes; the area Git makes it.</summary>
    internal GitViews.GitServices? Git { get; set; }

    /// <summary>Files dropped on a thread of the sidebar; the area Composer takes them.</summary>
    public Action<string, IReadOnlyList<Windows.Storage.IStorageItem>>? ThreadFiles { get; set; }
    public AppRegistry Registry { get; }

    /// <summary>Lines of an area in the menu of the tray icon: the bots.</summary>
    public List<Func<IReadOnlyList<MenuEntry>>> TrayItems { get; } = [];

    /// <summary>
    /// While set, every key press goes here first, with its shortcut (null: none) and whether it is Escape:
    /// the recording of a shortcut. True: it is taken.
    /// </summary>
    public Func<string?, bool, bool>? KeyCapture { get; set; }

    /// <summary>The handle of the main window, for the dialogs of Windows.</summary>
    internal Func<nint> MainWindowHandle { get; set; } = () => 0;

    /// <summary>Brings the main window in front of the others.</summary>
    internal Action ShowWindow { get; set; } = () => { };

    /// <summary>Ends the app, as "Quit" does.</summary>
    internal Action EndApp { get; set; } = () => { };

    /// <summary>The captures of windows and their shortcut; made once the main window is there.</summary>
    public SettingsPages.SnapShots? SnapShots { get; internal set; }

    /// <summary>Where the main window shows its dialogs.</summary>
    internal Func<Microsoft.UI.Xaml.XamlRoot?> MainRoot { get; set; } = () => null;

    /// <summary>The folder dialog of Windows; null when it is cancelled.</summary>
    public async Task<string?> PickFolderAsync()
    {
        var picker = new Windows.Storage.Pickers.FolderPicker { SuggestedStartLocation = Windows.Storage.Pickers.PickerLocationId.ComputerFolder };
        picker.FileTypeFilter.Add("*");
        WinRT.Interop.InitializeWithWindow.Initialize(picker, MainWindowHandle());
        return (await picker.PickSingleFolderAsync())?.Path;
    }

    /// <summary>The file dialog of Windows, for one file.</summary>
    public async Task<string?> PickFileAsync(string type = "*")
    {
        var picker = new Windows.Storage.Pickers.FileOpenPicker();
        picker.FileTypeFilter.Add(type);
        WinRT.Interop.InitializeWithWindow.Initialize(picker, MainWindowHandle());
        return (await picker.PickSingleFileAsync())?.Path;
    }

    /// <summary>"Save as" of Windows; null when it is cancelled.</summary>
    public async Task<string?> PickSaveAsync(string name, string extension, string kind)
    {
        var picker = new Windows.Storage.Pickers.FileSavePicker { SuggestedFileName = name };
        picker.FileTypeChoices.Add(kind, [extension]);
        WinRT.Interop.InitializeWithWindow.Initialize(picker, MainWindowHandle());
        return (await picker.PickSaveFileAsync())?.Path;
    }

    /// <summary>Shows a surface in its own window, one for each.</summary>
    public void OpenSurfaceWindow(SurfaceSpec surface)
    {
        if (!surfaces.TryGetValue(surface.Id, out var window))
        {
            surfaces[surface.Id] = window = new SurfaceWindow(this, surface);
            window.Closed += (_, _) => surfaces.Remove(surface.Id);
        }
        window.Activate();
    }

    public void CloseSurfaceWindows()
    {
        foreach (var w in surfaces.Values.ToList()) w.Close();
    }
}
