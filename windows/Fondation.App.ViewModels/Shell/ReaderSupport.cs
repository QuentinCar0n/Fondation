using Fondation.App.Core;
using Fondation.App.Settings;
using uniffi.fondation_client_core;

namespace Fondation.App.Shell;

/// <summary>
/// For a screen reader (ScreenReaderSupport.swift): the state of the thread in the title of the window, and
/// what changed in it. The words and the choice are the core's (<c>logic/threads/screen_reader</c>).
/// </summary>
public sealed class ReaderSupport
{
    public const string TitleKey = "pref.chat.srWindowTitle", SpeechKey = "pref.chat.srAnnouncements";
    private const int Most = 4;
    private readonly AppModel app;
    private string? thread, status;
    private List<SpokenItem> items = [];

    public ReaderSupport(AppModel app)
    {
        this.app = app;
        app.Facts.Changed += Look;
        app.Shell.PropertyChanged += (_, e) => { if (e.PropertyName is nameof(ShellViewModel.ThreadId) or nameof(ShellViewModel.Title)) Look(); };
        app.Prefs.Changed += key => { if (key == TitleKey) Look(); };
        Look();
    }

    public string WindowTitle { get; private set; } = Texts.Reader_Fondation;

    public event Action? TitleChanged;

    /// <summary>To say now, the most urgent last.</summary>
    public event Action<string>? Said;

    /// <summary>What an area just did: "Archived 2 threads".</summary>
    public void Say(string words) => Said?.Invoke(words);

    /// <summary>Also call when the timeline of the open thread changed.</summary>
    public void Look()
    {
        var id = app.Shell.ThreadId;
        var f = app.Facts.Thread(id);
        var now = f is null ? null : Rust.ThreadSpokenStatus(f.status, f.pendingApprovals, f.pendingRequestKind);
        var title = id is not null && app.Prefs.Bool(TitleKey) ? Rust.ThreadWindowTitle(now, app.Shell.Title) : Texts.Reader_Fondation;
        if (title != WindowTitle)
        {
            WindowTitle = title;
            TitleChanged?.Invoke();
        }
        var next = id is null ? [] : app.Core.Timeline(id).Select(i => new SpokenItem(i.Id, i.Type, i.Streaming, i.Text)).ToList();
        if (id is not null && id == thread)
        {
            foreach (var words in Rust.ThreadAnnouncements(status, now, items, next, app.Prefs.Text(SpeechKey)).TakeLast(Most)) Said?.Invoke(words);
        }
        (thread, status, items) = (id, now, next);
    }
}
