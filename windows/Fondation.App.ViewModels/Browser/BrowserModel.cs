using Fondation.App.Core;
using Fondation.App.Surfaces;
using uniffi.fondation_client_core;

namespace Fondation.App.Browser;

/// <summary>The web view of the browser, as its model drives it. The view gives it; a test has a fake.</summary>
public interface IBrowserPage
{
    void Open(string url);
    void Reload(bool ignoreCache);
    void SetZoom(double zoom);
    void SetMuted(bool on);

    /// <summary>False: nothing was found; null: this page cannot be searched.</summary>
    Task<bool?> FindAsync(string text, bool backwards);
    void EndFind();

    /// <summary>The picture of the page as a PNG, with the drawing over it; null: there is none.</summary>
    Task<byte[]?> CaptureAsync();
    Task ClearAsync(bool cookies);

    /// <summary>Films the page in this file until <see cref="StopRecordingAsync"/>; false: it cannot.</summary>
    Task<bool> StartRecordingAsync(string file, int framesPerSecond);

    /// <summary>False: there is no film.</summary>
    Task<bool> StopRecordingAsync();

    /// <summary>"Take control": the keyboard goes to the page, or comes back.</summary>
    void TakeKeyboard(bool on);
}

/// <summary>What the clipboard and the folder of the captures do; the app gives it.</summary>
public interface ICaptureStore
{
    bool CopyPicture(byte[] png);

    /// <summary>Downloads, else the desktop; null: there is no folder. FONDATION_CAPTURE_DIR replaces it.</summary>
    string? Folder { get; }
}

/// <summary>
/// The browser of this PC in the right panel (BrowserPreviewView): its address bar, its history, the device toolbar, the
/// drawing, the captures. The rules are in the core (<c>logic/browser</c>). Lives on the UI thread.
/// </summary>
public sealed class BrowserModel
{
    private readonly AppModel app;
    private readonly ICaptureStore store;
    private BrowserHistory history = new([], 0);
    private IBrowserPage? page;
    private int toastRound;

    public BrowserModel(AppModel app, ICaptureStore store)
    {
        (this.app, this.store) = (app, store);
        var usual = Rust.BrowserTabDefaults(app.Prefs.State, false);
        Zoom = usual.zoom;
        DeviceBar = usual.viewportWidth is not null;
        Device = Rust.BrowserDeviceDefault(usual.viewportWidth is { } w && usual.viewportHeight is { } h ? new ViewSize(w, h) : null);
        Recents = Rust.BrowserRecents(app.Prefs.State);
    }

    public event Action? Changed;

    /// <summary>"preview.focusUrl": the address takes the keyboard.</summary>
    public event Action? AddressAsked;

    private void Tell() => Changed?.Invoke();

    // The page

    /// <summary>The view is there. A page that waited opens now.</summary>
    public void Attach(IBrowserPage view)
    {
        page = view;
        page.SetZoom(Zoom);
        page.SetMuted(Muted);
        if (Url is { } url) page.Open(url);
    }

    public void Detach(IBrowserPage view)
    {
        if (ReferenceEquals(page, view)) page = null;
        if (Recording) { Recording = false; Tell(); }
    }

    private BrowserHistoryView View => Rust.BrowserHistoryView(history);
    public string? Url => View.url;
    public bool CanGoBack => View.canGoBack;
    public bool CanGoForward => View.canGoForward;

    /// <summary>What the page calls itself, for the tab of the panel.</summary>
    public string Title { get; private set; } = "";

    /// <summary>The page did not load: its host and why.</summary>
    public (string Host, string Why)? Failure { get; private set; }

    /// <summary>What is typed in the address bar; false: it opens nothing.</summary>
    public bool Navigate(string typed)
    {
        // A file of this PC, from the panel of the files.
        if (Path.IsPathFullyQualified(typed)) typed = new Uri(typed).AbsoluteUri;
        BrowserHistory? next;
        try { next = Rust.BrowserNavigate(app.Prefs.State, history, typed); }
        catch (StateException e) { app.Log($"browser: {e.GetType().Name}"); return false; }
        if (next is null) return false;
        history = next;
        Opened();
        return true;
    }

    public void Go(int step)
    {
        var next = Rust.BrowserHistoryGo(history, step);
        if (next.index == history.index) return;
        history = next;
        Opened();
    }

    private void Opened()
    {
        (Failure, Title, FindMissed) = (null, "", false);
        Recents = Rust.BrowserRecents(app.Prefs.State);
        page?.Open(Url!);
        Tell();
    }

    public void Reload(bool ignoreCache = false)
    {
        if (Url is null) return;
        Failure = null;
        page?.Reload(ignoreCache);
        Tell();
    }

    /// <summary>
    /// The web view went to this address. When the user clicked a link it is a new step of the history, so that Back
    /// comes back here; when the page of the bar was sent elsewhere, its address takes the place.
    /// </summary>
    public void Moved(string url, bool byLink)
    {
        if (url == Url || url.Length == 0 || url.StartsWith("about:", StringComparison.Ordinal) || Url is null) return;
        var (before, at) = (history.urls, (int)history.index);
        history = byLink ? new([.. before.Take(at + 1), url], history.index + 1) : new([.. before.Select((u, i) => i == at ? url : u)], history.index);
        Tell();
    }

    /// <summary>The page is there, with its title.</summary>
    public void Loaded(string title)
    {
        (Failure, Title) = (null, title);
        page?.SetZoom(Zoom);
        if (Url is { } url && title.Length > 0)
        {
            try { Rust.BrowserRecordRecent(app.Prefs.State, url, title); }
            catch (StateException e) { app.Log($"browser: {e.GetType().Name}"); }
            Recents = Rust.BrowserRecents(app.Prefs.State);
        }
        Tell();
    }

    public void Failed(string why)
    {
        var host = Uri.TryCreate(Url, UriKind.Absolute, out var u) && u.Host.Length > 0 ? u.Host : Url ?? "";
        Failure = (host, why);
        Tell();
    }

    public void OpenOutside()
    {
        if (Url is { } url) app.OpenLink(url);
    }

    // Zoom, sound

    public double Zoom { get; private set; }
    public string? ZoomBadge => Rust.BrowserZoom(Zoom, BrowserCommand.Refresh).badge;
    public int ZoomPercent => (int)Math.Round(Zoom * 100);

    internal void SetZoom(BrowserCommand command)
    {
        Zoom = Rust.BrowserZoom(Zoom, command).zoom;
        page?.SetZoom(Zoom);
        Tell();
    }

    public void ZoomIn() => SetZoom(BrowserCommand.ZoomIn);
    public void ZoomOut() => SetZoom(BrowserCommand.ZoomOut);
    public void ResetZoom() => SetZoom(BrowserCommand.ResetZoom);

    /// <summary>"Mute tab".</summary>
    public bool Muted { get; set { field = value; page?.SetMuted(value); } }

    /// <summary>The shortcuts <c>preview.*</c>; false: not one of them, or nothing to do.</summary>
    public bool Run(string command)
    {
        switch (Rust.BrowserCommand(command))
        {
            case BrowserCommand.Refresh when Url is not null: Reload(); return true;
            case BrowserCommand.FocusUrl: AddressAsked?.Invoke(); return true;
            case BrowserCommand.Find: OpenFind(); return true;
            case { } zoom and (BrowserCommand.ZoomIn or BrowserCommand.ZoomOut or BrowserCommand.ResetZoom): SetZoom(zoom); return true;
            default: return false;
        }
    }

    // Find

    public bool Finding { get; private set; }
    public string FindText { get; private set; } = "";
    public bool FindMissed { get; private set; }

    public void OpenFind()
    {
        if (Url is null || page is null || Failure is not null) { Say(Rust.BrowserFindUnavailable(), 2200); return; }
        Finding = true;
        Tell();
    }

    public void CloseFind()
    {
        (Finding, FindText, FindMissed) = (false, "", false);
        page?.EndFind();
        Tell();
    }

    public void SetFindText(string text)
    {
        if (text == FindText) return;
        (FindText, FindMissed) = (text, false);
        Tell();
    }

    public async Task FindAsync(bool backwards)
    {
        if (page is null || FindText.Length == 0) return;
        var words = FindText;
        var found = await page.FindAsync(words, backwards);
        if (words != FindText) return;
        FindMissed = found != true;
        Tell();
    }

    // Drawing

    private readonly BrowserDrawing drawing = new();
    public bool Annotating { get; private set; }
    internal BrowserDrawingView Drawing { get; private set; } = new([], false, false);

    /// <summary>"Annotate" and "Cancel annotation", "Done".</summary>
    public void Annotate(bool on)
    {
        Annotating = on && Url is not null;
        if (!Annotating) Drawing = drawing.Clear();
        Tell();
    }

    public void Draw(double x, double y, bool begins) => Drawing = drawing.Draw(new(x, y), begins);
    public void UndoStroke() { Drawing = drawing.Undo(); Tell(); }
    public void ClearDrawing() { Drawing = drawing.Clear(); Tell(); }

    // The device toolbar

    public bool DeviceBar { get; private set; }
    internal BrowserDevice Device { get; private set; }

    public void ShowDeviceBar(bool on) { DeviceBar = on; Tell(); }

    /// <summary>What the toolbar and the page show in this room.</summary>
    internal BrowserDeviceView Fit(double width, double height) => Rust.BrowserDeviceView(Device, new(width, height), DeviceBar);

    public void ChoosePreset(string name) { Device = Rust.BrowserChoosePreset(Device, name); Tell(); }

    internal void Change(double width, double height, BrowserDeviceChange change) { Device = Rust.BrowserDeviceChange(Device, new(width, height), change); Tell(); }

    // The toast, the cards

    /// <summary>In the panel, for a moment.</summary>
    public string? Toast { get; private set; }

    /// <summary>The file of the card "Screenshot saved", then of "Recording saved".</summary>
    public string? Capture { get; private set; }
    public bool CapturePathCopied { get; private set; }
    public string? Film { get; private set; }

    private void Say(BrowserToast toast)
    {
        var view = Rust.BrowserToast(toast);
        Say(view.text, (int)(view.shownMs ?? 2200));
    }

    private async void Say(string text, int ms)
    {
        var mine = ++toastRound;
        Toast = text;
        Tell();
        await Task.Delay(ms);
        if (mine != toastRound) return;
        Toast = null;
        Tell();
    }

    private string? FileFor(BrowserCapture kind)
    {
        if (store.Folder is not { } folder) return null;
        var now = DateTime.Now;
        return Path.Combine(folder, Rust.BrowserCaptureName(kind, new LocalTime(now.Year, (byte)now.Month, (byte)now.Day, (byte)now.Hour, (byte)now.Minute, (byte)now.Second), "mp4"));
    }

    public async Task ScreenshotAsync()
    {
        if (page is null || await page.CaptureAsync() is not { } png) { Say(BrowserToast.ScreenshotFailed); return; }
        store.CopyPicture(png);
        var file = FileFor(BrowserCapture.Screenshot);
        try
        {
            if (file is null) { Say(BrowserToast.ScreenshotCopied); return; }
            await File.WriteAllBytesAsync(file, png);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Say(BrowserToast.ScreenshotCopied); return; }
        (Capture, CapturePathCopied) = (file, false);
        Tell();
        await Task.Delay((int)(Rust.BrowserToast(BrowserToast.ScreenshotSaved).shownMs ?? 8000));
        if (Capture != file) return;
        Capture = null;
        Tell();
    }

    public void CopyCapturePath()
    {
        if (Capture is null) return;
        if (app.TryCopy(Capture)) { CapturePathCopied = true; Tell(); }
        else Say(BrowserToast.ScreenshotPathNotCopied);
    }

    public void CopyFilmPath() => Say(Film is { } f && app.TryCopy(f) ? BrowserToast.PathCopied : BrowserToast.RecordingPathNotCopied);

    public void DismissCapture() { Capture = null; Tell(); }
    public void DismissFilm() { Film = null; Tell(); }

    /// <summary>"Attach to chat": the file goes to the message being written.</summary>
    public void Attach(string file)
    {
        app.Conversation.Composer?.Attach(file);
        if (Capture == file) DismissCapture();
        if (Film == file) DismissFilm();
    }

    public bool Recording { get; private set; }
    private string? filming;

    public async Task ToggleRecordingAsync()
    {
        if (Recording)
        {
            Recording = false;
            Tell();
            if (page is not null && await page.StopRecordingAsync()) { Film = filming; Tell(); }
            else Say(BrowserToast.RecordingNotSaved);
            return;
        }
        filming = FileFor(BrowserCapture.Recording);
        var rate = (int)Rust.BrowserTabDefaults(app.Prefs.State, false).recordingFps;
        if (page is null || Url is null || filming is null || !await page.StartRecordingAsync(filming, rate)) { Say(BrowserToast.RecordingNotStarted); return; }
        Recording = true;
        Tell();
    }

    public async Task ClearAsync(bool cookies)
    {
        if (page is null) return;
        await page.ClearAsync(cookies);
        page.Reload(false);
        Say(cookies ? BrowserToast.CookiesCleared : BrowserToast.CacheCleared);
    }

    // The page without a page

    internal IReadOnlyList<BrowserRecent> Recents { get; private set; }
    internal IReadOnlyList<LocalServer> Servers { get; private set; } = [];

    public void Forget(string? url)
    {
        try
        {
            if (url is null) Rust.BrowserClearRecents(app.Prefs.State);
            else Rust.BrowserRemoveRecent(app.Prefs.State, url);
        }
        catch (StateException e) { app.Log($"browser: {e.GetType().Name}"); }
        Recents = Rust.BrowserRecents(app.Prefs.State);
        Tell();
    }

    /// <summary>The web servers that this machine's threads started; those of another machine are not ours to see.</summary>
    internal async Task SearchServersAsync(Func<(List<PortListener> Listeners, List<ProcessParent> Parents)> ports)
    {
        if (app.Core is not IServerSearch search || app.Core.BaseUrl is not { IsLoopback: true }) return;
        var (listeners, parents) = await Task.Run(ports);
        Servers = await search.ServersAsync(listeners, parents, []);
        Tell();
    }
}
