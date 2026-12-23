using CommunityToolkit.Mvvm.ComponentModel;
using CommunityToolkit.Mvvm.Input;
using Fondation.App.Commands;
using Fondation.App.Core;
using Fondation.App.Settings;

namespace Fondation.App.Shell;

/// <summary>The pages that take the place of the conversation (MainPage). An area names its own.</summary>
public static class PageIds
{
    public const string PullRequests = "pullRequests", Issues = "issues", Workflows = "workflows", Health = "health", Bot = "bot",
        Automation = "automation";
}

/// <summary>
/// What the main window shows: the open thread or the draft of a new one, a page over it, the right
/// panel, what is open above, and the state of the connection. Lives on the UI thread;
/// <paramref name="post"/> of the constructor brings the events of the core there.
/// </summary>
public sealed partial class ShellViewModel : ObservableObject
{
    public const string SidebarWidthKey = "fondation.sidebar.width";
    private readonly ICoreClient core;
    private readonly AppSession session;
    private readonly List<string> back = [], forward = [];

    public ShellViewModel(ICoreClient core, AppSession session, SettingsStore settings, Prefs prefs, Action<Action> post, Action<string> log)
    {
        this.core = core;
        this.session = session;
        Prefs = prefs;
        Sidebar = new SidebarViewModel(settings, prefs, id => Open(id), () => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        Thread = new ThreadPageViewModel(core, log);
        ShowShell();
        UpdateLink();
        session.LinkChanged += () => post(UpdateLink);
        core.Event += e => post(() =>
        {
            if (e is CoreEvent.ShellChanged or CoreEvent.ConnectionChanged) ShowShell();
            if (e is CoreEvent.TimelineChanged t) Thread.Refresh(t.ThreadId);
            if (e is CoreEvent.Notice n) log($"notice: {n.Message}");
        });
    }

    public Prefs Prefs { get; }
    public SidebarViewModel Sidebar { get; }
    public ThreadPageViewModel Thread { get; }
    public Overlays Overlays { get; } = new();

    /// <summary>The open thread, or null: the draft of a new one.</summary>
    [ObservableProperty, NotifyPropertyChangedFor(nameof(HasThread))] public partial string? ThreadId { get; private set; }

    /// <summary>The page over the conversation, or null.</summary>
    [ObservableProperty] public partial string? Page { get; private set; }

    /// <summary>What the page is about: a bot, an automation.</summary>
    [ObservableProperty] public partial string? PageArgument { get; private set; }

    [ObservableProperty] public partial bool SidebarVisible { get; set; } = true;

    [ObservableProperty, NotifyPropertyChangedFor(nameof(RightPanelVisible))]
    public partial PanelTabs Panel { get; set; } = new PanelTabs().Show(true);

    /// <summary>The open thread as the shell last described it; null in a draft.</summary>
    [ObservableProperty, NotifyPropertyChangedFor(nameof(Title), nameof(IsWorking))]
    public partial ThreadInfo? Current { get; private set; }

    /// <summary>Its project; null without one.</summary>
    [ObservableProperty, NotifyPropertyChangedFor(nameof(ProjectName), nameof(HasProject), nameof(ProjectPath), nameof(ActiveProject))]
    public partial ProjectInfo? CurrentProject { get; private set; }

    /// <summary>The project a draft starts in.</summary>
    [ObservableProperty, NotifyPropertyChangedFor(nameof(ActiveProject))] public partial ProjectInfo? DraftProject { get; private set; }

    [ObservableProperty] public partial Link Link { get; private set; } = new(LinkPhase.Connecting, "");

    public bool RightPanelVisible => Panel.Open;
    public bool HasThread => ThreadId is not null;
    public bool HasProject => CurrentProject is not null;

    /// <summary>The open thread runs a turn.</summary>
    public bool IsWorking => Current is { } t && ThreadStatuses.IsWorking(t.Status);

    /// <summary>Where files are looked for and new threads start.</summary>
    public ProjectInfo? ActiveProject => CurrentProject ?? DraftProject;
    public string Title => Current?.Title ?? Texts.Shell_NewChat;
    public string ProjectName => CurrentProject?.Name ?? "";
    public string ProjectPath => CurrentProject?.RootPath ?? "";

    /// <summary>The name of this machine as its daemon gives it.</summary>
    public string MachineName => core.Shell?.EnvironmentName is { Length: > 0 } name ? name : Texts.Connection_ThisPc;

    /// <summary>The projects a person sees: not the built-in one, not those of the bots.</summary>
    public IReadOnlyList<ProjectInfo> Projects =>
        [.. (core.Shell?.Projects ?? []).Where(p => p.Id != ProjectInfo.NoProjectId && !ProjectInfo.IsBotProject(p.Id))];

    /// <summary>Raised with the thread that was open and the one that is: drafts and scroll places follow it.</summary>
    public event Action<string?, string?>? ThreadChanged;

    /// <summary>The user asked for a new chat, also when one was already open: the composer takes the focus.</summary>
    public event Action? DraftStarted;

    /// <summary>Any thread of the machine that works: keeps the PC awake.</summary>
    public bool AnyWorking => core.Shell?.Threads.Any(t => ThreadStatuses.IsWorking(t.Status)) == true;

    [RelayCommand]
    private void ToggleSidebar() => SidebarVisible = !SidebarVisible;

    [RelayCommand]
    private void ToggleRightPanel() => Panel = Panel.Show(!Panel.Open);

    [RelayCommand]
    private void NewChat() => StartDraft();

    [RelayCommand]
    private void Retry() => session.Retry();

    [RelayCommand(CanExecute = nameof(CanGoBack))]
    private void GoBack() => Travel(back, forward);

    [RelayCommand(CanExecute = nameof(CanGoForward))]
    private void GoForward() => Travel(forward, back);

    private bool CanGoBack => back.Count > 0;
    private bool CanGoForward => forward.Count > 0;

    /// <summary>Leaves the daemon alone until the user asks for it again.</summary>
    public void Disconnect() => session.Disconnect();

    /// <summary>The command Back: closes an open page first, then goes back in the threads.</summary>
    public void Back()
    {
        if (Overlays.IsOpen(OverlayIds.Usage)) Overlays.Close(OverlayIds.Usage);
        else if (Page is not null) ClosePage();
        else if (CanGoBack) GoBack();
    }

    /// <summary>Opens a thread, and closes the page that covers it.</summary>
    public void Open(string threadId)
    {
        ClosePage();
        Select(threadId, false);
    }

    /// <summary>A new chat, in this project when one is given.</summary>
    public void StartDraft(string? projectId = null)
    {
        if (projectId is not null) DraftProject = core.Shell?.Projects.FirstOrDefault(p => p.Id == projectId) ?? DraftProject;
        ClosePage();
        Select(null, false);
        DraftStarted?.Invoke();
    }

    public void ShowPage(string page, string? argument = null)
    {
        PageArgument = argument;
        Page = page;
    }

    public void ClosePage()
    {
        Page = null;
        PageArgument = null;
    }

    /// <summary>
    /// The order of Previous, Next and Jump: the one of the sidebar. (The core does not say yet which
    /// threads are pinned: they come in its own order.)
    /// </summary>
    public IReadOnlyList<string> NavigationOrder => Sidebar.ThreadOrder;

    /// <summary>The next (1) or the previous (-1) thread, around the ends.</summary>
    public void Step(int by)
    {
        var order = NavigationOrder;
        if (order.Count == 0) return;
        var at = ThreadId is null ? -1 : order.ToList().IndexOf(ThreadId);
        Open(order[at < 0 ? (by > 0 ? 0 : order.Count - 1) : (at + by + order.Count) % order.Count]);
    }

    /// <summary>The Nth thread of the order; false when there is none.</summary>
    public bool Jump(int number)
    {
        var order = NavigationOrder;
        if (number < 1 || number > order.Count) return false;
        Open(order[number - 1]);
        return true;
    }

    private void Travel(List<string> from, List<string> to)
    {
        var target = from[^1];
        from.RemoveAt(from.Count - 1);
        if (ThreadId is { } here) to.Add(here);
        Select(target, true);
    }

    private void Select(string? id, bool travelling)
    {
        var before = ThreadId;
        if (before != id)
        {
            if (before is not null && !travelling)
            {
                back.Add(before);
                forward.Clear();
            }
            ThreadId = id;
            _ = Thread.OpenAsync(id);
            Sidebar.Select(id);
            UpdateCurrent();
            ThreadChanged?.Invoke(before, id);
        }
        GoBackCommand.NotifyCanExecuteChanged();
        GoForwardCommand.NotifyCanExecuteChanged();
    }

    private void ShowShell()
    {
        Sidebar.Show(core.Shell);
        UpdateCurrent();
        OnPropertyChanged(nameof(MachineName));
        OnPropertyChanged(nameof(Projects));
        OnPropertyChanged(nameof(AnyWorking));
    }

    private void UpdateCurrent()
    {
        var shell = core.Shell;
        var found = shell?.Threads.FirstOrDefault(t => t.Id == ThreadId);
        // Settled or archived while open: the page keeps what it showed.
        Current = found ?? (Current?.Id == ThreadId ? Current : null);
        CurrentProject = Current?.ProjectId is { } id && id != ProjectInfo.NoProjectId
            ? shell?.Projects.FirstOrDefault(p => p.Id == id)
            : null;
        if (DraftProject is { } draft && shell is not null && shell.Projects.All(p => p.Id != draft.Id)) DraftProject = null;
        DraftProject ??= Projects.Count > 0 ? Projects[0] : null;
    }

    private void UpdateLink() => Link = session.Link;
}
