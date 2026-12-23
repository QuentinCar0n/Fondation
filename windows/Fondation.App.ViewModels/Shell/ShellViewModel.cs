using CommunityToolkit.Mvvm.ComponentModel;
using CommunityToolkit.Mvvm.Input;
using Fondation.App.Core;
using Fondation.App.Settings;

namespace Fondation.App.Shell;

/// <summary>
/// What the content area shows. A new page is a value here, and a line in MainPages of the app.
/// </summary>
public enum MainPage { NewChat, Thread }

/// <summary>Where the user is, for back and forward.</summary>
public sealed record Place(MainPage Page, string? ThreadId = null);

/// <summary>
/// The main window: the sidebar, the open thread and its header, the right panel, the state of the
/// connection. Lives on the UI thread; <paramref name="post"/> brings the events of the core there.
/// </summary>
public sealed partial class ShellViewModel : ObservableObject
{
    private readonly ICoreClient core;
    private readonly AppSession session;
    private readonly SettingsStore settings;
    private readonly Stack<Place> back = new(), forward = new();
    private Place here = new(MainPage.NewChat);

    public ShellViewModel(ICoreClient core, AppSession session, SettingsStore settings, Action<Action> post, Action<string> log)
    {
        this.core = core;
        this.session = session;
        this.settings = settings;
        SidebarVisible = settings.Current.SidebarVisible;
        Sidebar = new SidebarViewModel(settings, id => Open(id), () => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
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

    public SidebarViewModel Sidebar { get; }

    public ThreadPageViewModel Thread { get; }

    [ObservableProperty] public partial MainPage Page { get; private set; }
    [ObservableProperty] public partial bool SidebarVisible { get; set; }
    [ObservableProperty] public partial bool RightPanelVisible { get; set; }

    /// <summary>The open thread as the shell last described it; null on the new chat page.</summary>
    [ObservableProperty, NotifyPropertyChangedFor(nameof(Title), nameof(HasThread))]
    public partial ThreadInfo? Current { get; private set; }

    /// <summary>Its project; null without one.</summary>
    [ObservableProperty, NotifyPropertyChangedFor(nameof(ProjectName), nameof(HasProject), nameof(ProjectPath))]
    public partial ProjectInfo? CurrentProject { get; private set; }

    [ObservableProperty] public partial Link Link { get; private set; } = new(LinkPhase.Connecting, "");

    public bool HasThread => Current is not null;
    public bool HasProject => CurrentProject is not null;
    public string Title => Current?.Title ?? "New chat";
    public string ProjectName => CurrentProject?.Name ?? "";
    public string ProjectPath => CurrentProject?.RootPath ?? "";

    /// <summary>The name of this machine as its daemon gives it.</summary>
    public string MachineName => core.Shell?.EnvironmentName ?? "";

    [RelayCommand]
    private void ToggleSidebar() => SidebarVisible = !SidebarVisible;

    [RelayCommand]
    private void ToggleRightPanel() => RightPanelVisible = !RightPanelVisible;

    [RelayCommand]
    private void NewChat() => Open(null);

    [RelayCommand]
    private void Retry() => session.Retry();

    [RelayCommand(CanExecute = nameof(CanGoBack))]
    private void GoBack() => Travel(back, forward);

    [RelayCommand(CanExecute = nameof(CanGoForward))]
    private void GoForward() => Travel(forward, back);

    private bool CanGoBack => back.Count > 0;
    private bool CanGoForward => forward.Count > 0;

    /// <summary>Opens a thread, or the new chat page with null.</summary>
    public void Open(string? threadId) =>
        Go(threadId is null ? new Place(MainPage.NewChat) : new Place(MainPage.Thread, threadId));

    /// <summary>Opens a page of the content area.</summary>
    public void Go(Place place)
    {
        if (place == here) return;
        back.Push(here);
        forward.Clear();
        Show(place);
    }

    partial void OnSidebarVisibleChanged(bool value) => settings.Update(s => s with { SidebarVisible = value });

    private void Travel(Stack<Place> from, Stack<Place> to)
    {
        to.Push(here);
        Show(from.Pop());
    }

    private void Show(Place place)
    {
        here = place;
        _ = Thread.OpenAsync(place.ThreadId);
        Sidebar.Select(place.ThreadId);
        UpdateCurrent();
        Page = place.Page;
        GoBackCommand.NotifyCanExecuteChanged();
        GoForwardCommand.NotifyCanExecuteChanged();
    }

    private void ShowShell()
    {
        Sidebar.Show(core.Shell);
        UpdateCurrent();
        OnPropertyChanged(nameof(MachineName));
    }

    private void UpdateCurrent()
    {
        var shell = core.Shell;
        var found = shell?.Threads.FirstOrDefault(t => t.Id == Thread.ThreadId);
        // Settled or archived while open: the page keeps what it showed.
        Current = found ?? (Current?.Id == Thread.ThreadId ? Current : null);
        CurrentProject = Current?.ProjectId is { } id && id != ProjectInfo.NoProjectId
            ? shell?.Projects.FirstOrDefault(p => p.Id == id)
            : null;
    }

    private void UpdateLink() => Link = session.Link;
}
