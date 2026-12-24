using System.Text.Json;
using Fondation.App.Commands;
using Fondation.App.Conversation;
using Fondation.App.Core;
using Fondation.App.Palette;
using Fondation.App.Settings;
using Fondation.App.Shell;

namespace Fondation.App;

/// <summary>What the model asks of Windows: the clipboard, the browser, the end of the app.</summary>
public interface IPlatform
{
    bool Copy(string text);
    void OpenLink(string url);

    /// <summary>Opens a file with its program; false when Windows refuses.</summary>
    bool OpenFile(string path);
    void Quit();

    /// <summary>Moves the keyboard to the next (or previous) pane of the window.</summary>
    void MoveFocus(bool forward);
}

/// <summary>
/// The app without its views: what the areas share. Made once at the start; the views get it through
/// <c>AppServices</c>. Lives on the UI thread.
/// </summary>
public class AppModel
{
    public static readonly IReadOnlyList<(string Id, string Title)> Appearances =
        [("light", Texts.Appearance_Light), ("dark", Texts.Appearance_Dark), ("system", Texts.Appearance_System)];

    private const string PinnedKey = "fondation.sidebar.pinnedProjects";
    private readonly IPlatform platform;

    public AppModel(ICoreClient core, AppSession session, SettingsStore settings, Prefs prefs, string keybindingsFile, IPlatform platform,
        Action<Action> post, Action<string> log)
    {
        this.platform = platform;
        Core = core;
        Session = session;
        Settings = settings;
        Prefs = prefs;
        Log = log;
        Post = post;
        Clock = new Clock(prefs);
        Daemon = new DaemonSettings(core, settings, prefs);
        Overrides = new ProjectOverrides(this);
        Policy = new PolicyModel(this);
        Keys = new KeyMap(prefs, keybindingsFile, log);
        Commands = new CommandCenter(log);
        Shell = new ShellViewModel(core, session, settings, prefs, post, log);
        Facts = new MachineFacts(core, post);
        Threads = new ThreadActions(core, Facts, Toasts);
        Quit = new QuitGuard(TimeProvider.System, () => prefs.Text(QuitGuard.Key), platform.Quit);
        Palette = new PaletteContent(this);
        Banners = new ThreadBannersViewModel(core, Shell, Facts, Toasts, OpenSettings, text => Copy(text, ""));
        Reader = new ReaderSupport(this);
        Launch = new LaunchMemory(this);
        ShellCommands.Register(this);
        Conversation = new ConversationModel(this);
        Conversation.Place = new ReadingPlace(this);
        Facts.Changed += Banners.Refresh;
        Shell.ThreadChanged += (_, _) => Banners.Refresh();
        core.Event += e =>
        {
            if (e is CoreEvent.ConnectionChanged { State: CoreConnection.Online }) post(() => _ = OnlineAsync());
            if (e is CoreEvent.TimelineChanged t) post(() => { if (t.ThreadId == Shell.ThreadId) Reader.Look(); });
        };
    }

    public ICoreClient Core { get; }
    public AppSession Session { get; }
    public SettingsStore Settings { get; }
    public Prefs Prefs { get; }
    public DaemonSettings Daemon { get; }

    /// <summary>The values the machine keeps for all its devices.</summary>
    public IMachineData Data => Core.Data(Prefs.State);
    public ProjectOverrides Overrides { get; }

    public PolicyModel Policy { get; }

    /// <summary>The project the settings speak of.</summary>
    public SettingsScope Scope { get; } = new();
    public KeyMap Keys { get; }
    public CommandCenter Commands { get; }
    public ShellViewModel Shell { get; }
    public MachineFacts Facts { get; }
    public ThreadActions Threads { get; }
    public ToastCenter Toasts { get; } = new();
    public QuitGuard Quit { get; }
    public PaletteContent Palette { get; }
    public ThreadBannersViewModel Banners { get; }
    public ReaderSupport Reader { get; }
    public LaunchMemory Launch { get; }
    public Action<string> Log { get; }

    /// <summary>Runs on the UI thread.</summary>
    public Action<Action> Post { get; }
    public Clock Clock { get; }

    /// <summary>What the rows and the menus of a conversation do; the composer registers itself there.</summary>
    public ConversationModel Conversation { get; }

    /// <summary>The theme of the daemon was taken over ours: several keys changed at once.</summary>
    public const string ThemeKv = "settings.appTheme";

    /// <summary>The settings sheet, on a page by its slug when one is given.</summary>
    public void OpenSettings(string slug) => Shell.Overlays.Show(OverlayIds.Settings, slug.Length == 0 ? null : slug);

    /// <summary>The file picker or the search in files, from the palette: Back returns there.</summary>
    public void OpenPicker(string overlay) => Shell.Overlays.Show(overlay, OverlayIds.Palette);

    /// <summary>Shows a file of the open project in the right panel. The panel area reads <see cref="FileToShow"/>.</summary>
    public void OpenProjectFile(string path, int line = 0)
    {
        if (Shell.ActiveProject is not { } project) return;
        FileToShow = (project.Id, path, line);
        Shell.Panel = Shell.Panel.OpenTab("files");
        FileAsked?.Invoke(project.Id, path, line);
    }

    public (string ProjectId, string Path, int Line)? FileToShow { get; private set; }

    /// <summary>Project, path, line (0: none).</summary>
    public event Action<string, string, int>? FileAsked;

    public void OpenLink(string url) => platform.OpenLink(url);

    public bool OpenFile(string path) => platform.OpenFile(path);

    public void MoveFocus(bool forward) => platform.MoveFocus(forward);

    /// <summary>Copies; the caller says when it fails.</summary>
    public bool TryCopy(string text) => platform.Copy(text);

    /// <summary>Copies, and says so when it fails: "Could not copy the PR number".</summary>
    public bool Copy(string text, string what)
    {
        if (platform.Copy(text)) return true;
        Toasts.Show(ToastKind.Error, what.Length == 0 ? Texts.Copy_Failed : Texts.Copy_FailedWhat.Fill(("what", what)), Texts.Copy_FailedDetail);
        return false;
    }

    public IReadOnlyList<string> PinnedProjects
    {
        get
        {
            try { return JsonSerializer.Deserialize<string[]>(Prefs.Text(PinnedKey)) ?? []; }
            catch (JsonException) { return []; }
        }
    }

    public void TogglePinnedProject(string id)
    {
        var now = PinnedProjects;
        Prefs.Set(PinnedKey, JsonSerializer.Serialize(now.Contains(id) ? now.Where(p => p != id) : now.Append(id)));
    }

    /// <summary>The theme for the other devices of the user, after a change of a <c>fondation.theme</c> key.</summary>
    public async Task PushThemeAsync() => await Core.PutKvAsync(ThemeKv, Rust.ThemeSyncPayload(Prefs.State));

    private async Task OnlineAsync()
    {
        await Daemon.LoadAsync();
        if (await Core.GetKvAsync(ThemeKv) is { } theme)
        {
            try { Rust.ApplyThemePayload(Prefs.State, theme); }
            catch (uniffi.fondation_client_core.StateException e) { Log($"theme of the daemon not kept: {e.GetType().Name}"); }
        }
        await Keys.SyncAsync(Core);
        await new SettingsImport(this).SyncAsync();
    }
}
