using System.Runtime.InteropServices;
using Fondation.App.Browser;
using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using Windows.Storage.Streams;

namespace Fondation.App.BrowserViews;

/// <summary>The web views of the browser: one folder of data for each profile, shared by all that show it.</summary>
internal sealed class WebProfiles
{
    private readonly AppServices services;
    private readonly Dictionary<string, Task<CoreWebView2Environment>> environments = [];
    private readonly Dictionary<string, List<WeakReference<CoreWebView2>>> open = [];

    public WebProfiles(AppServices services, BrowserProfiles profiles)
    {
        this.services = services;
        Profiles = profiles;
        profiles.InUse = name => environments.ContainsKey(name);
        profiles.ClearOpen = async name =>
        {
            foreach (var one in open.GetValueOrDefault(name) ?? []) if (one.TryGetTarget(out var core)) { await core.Profile.ClearBrowsingDataAsync(); return; }
            throw new InvalidOperationException(Texts.Browser_ProfileInUse);
        };
    }

    public BrowserProfiles Profiles { get; }

    /// <summary>Starts the view in the default profile, with the cookies that waited for it.</summary>
    public async Task<CoreWebView2?> StartAsync(WebView2 view)
    {
        var name = Profiles.Default;
        try
        {
            if (!environments.TryGetValue(name, out var made))
                environments[name] = made = CoreWebView2Environment.CreateWithOptionsAsync(null, Profiles.Folder(name), new CoreWebView2EnvironmentOptions()).AsTask();
            await view.EnsureCoreWebView2Async(await made);
            var core = view.CoreWebView2;
            if (!open.TryGetValue(name, out var list)) open[name] = list = [];
            list.RemoveAll(w => !w.TryGetTarget(out _));
            list.Add(new(core));
            var waiting = Profiles.WaitingFor(name);
            foreach (var c in waiting)
            {
                try
                {
                    var cookie = core.CookieManager.CreateCookie(c.name, c.value, c.domain, c.path);
                    if (c.expires is { } at) cookie.Expires = at;
                    (cookie.IsSecure, cookie.IsHttpOnly) = (c.secure, c.httpOnly);
                    core.CookieManager.AddOrUpdateCookie(cookie);
                }
                // One the web view refuses does not keep the others out.
                catch (Exception e) when (e is COMException or ArgumentException) { }
            }
            if (waiting.Count > 0) Profiles.Taken(name);
            return core;
        }
        catch (Exception e) when (e is COMException or FileNotFoundException or InvalidOperationException or ArgumentException or UnauthorizedAccessException)
        {
            services.Log($"browser: {e.GetType().Name} {e.HResult:X8}");
            environments.Remove(name);
            return null;
        }
    }
}

/// <summary>A page of the browser of this PC (ManagedWebView): the web view, and what its model asks of it.</summary>
internal sealed partial class WebPage : UserControl, IBrowserPage
{
    /// <summary>The keys of the app that the page would keep: they are said to the app, which knows them by its commands.</summary>
    private const string Keys = """
        (function(){if(window!==window.top)return;window.addEventListener('keydown',function(e){
        var k=e.key.toLowerCase(),c=null;
        if(e.key==='Escape'&&e.shiftKey)c='release';
        else if(e.ctrlKey&&!e.altKey&&!e.shiftKey&&(k==='r'||k==='l'||k==='f'||k==='0'||k==='-'||k==='='||k==='+'))c='ctrl+'+k;
        if(!c)return;e.preventDefault();e.stopImmediatePropagation();window.chrome.webview.postMessage('fondation:'+c);},true);})();
        """;

    private readonly AppServices services;
    private readonly WebProfiles profiles;
    private readonly WebView2 view = new();
    private CoreWebView2? core;
    private string? wanted;
    private double zoom = 1;
    private bool muted, asked;
    private PageRecorder? recorder;

    /// <summary>Went elsewhere, by a link of the page or not; loaded, with its title; not loaded, with the reason.</summary>
    public event Action<string, bool>? Moved;
    public event Action<string>? Loaded_;
    public event Action<string>? Failed;

    /// <summary>A shortcut of the app pressed in the page.</summary>
    public event Action<string>? Command;

    /// <summary>The page took the keyboard, or gave it back.</summary>
    public event Action<bool>? Keyboard;

    public WebPage(AppServices services, WebProfiles profiles)
    {
        (this.services, this.profiles) = (services, profiles);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        Content = view.Named(Texts.Panel_Preview, "fd.browser.page");
        var started = false;
        view.Loaded += async (_, _) => { if (started) return; started = true; await StartAsync(); };
        view.GotFocus += (_, _) => { HasKeyboard = true; Keyboard?.Invoke(true); };
        view.LostFocus += (_, _) => { HasKeyboard = false; Keyboard?.Invoke(false); };
        this.While(() => Tokens.Changed += Paint, () => Tokens.Changed -= Paint);
    }

    public bool HasKeyboard { get; private set; }

    /// <summary>What a screen reader has of the web view.</summary>
    public AutomationPeer? WebPeer => FrameworkElementAutomationPeer.CreatePeerForElement(view);

    /// <summary>The drawing over the page, for its picture; null: there is none.</summary>
    public Func<UIElement?>? Drawing { get; set; }

    private async Task StartAsync()
    {
        core = await profiles.StartAsync(view);
        if (core is null) { Failed?.Invoke(Texts.Browser_NoWebView); return; }
        var s = core.Settings;
        // Its own find bar, zoom and reload would come beside those of the app.
        (s.AreBrowserAcceleratorKeysEnabled, s.IsStatusBarEnabled, s.AreHostObjectsAllowed) = (false, false, false);
        core.WebMessageReceived += (_, e) =>
        {
            string said;
            try { said = e.TryGetWebMessageAsString(); }
            catch (ArgumentException) { return; }
            if (said.StartsWith("fondation:", StringComparison.Ordinal)) Said(said["fondation:".Length..]);
        };
        // A page that opens a window opens in this one.
        core.NewWindowRequested += (_, e) =>
        {
            e.Handled = true;
            if (e.Uri.StartsWith("http", StringComparison.OrdinalIgnoreCase)) core.Navigate(e.Uri);
        };
        core.NavigationStarting += (_, e) => { if (!e.IsRedirected) asked = e.Uri == wanted; };
        core.SourceChanged += (_, _) => Moved?.Invoke(core.Source, !asked);
        core.NavigationCompleted += async (_, e) =>
        {
            if (e.WebErrorStatus == CoreWebView2WebErrorStatus.OperationCanceled) return;
            if (!e.IsSuccess && e.HttpStatusCode == 0) { Failed?.Invoke($"{Words(e.WebErrorStatus)} (WebView2 {e.WebErrorStatus})"); return; }
            await ZoomAsync();
            asked = false;
            Loaded_?.Invoke(core.DocumentTitle);
        };
        core.DocumentTitleChanged += (_, _) => Loaded_?.Invoke(core.DocumentTitle);
        core.ProcessFailed += (_, e) => { if (e.ProcessFailedKind == CoreWebView2ProcessFailedKind.RenderProcessExited) DispatcherQueue.TryEnqueue(core.Reload); };
        Paint();
        core.IsMuted = muted;
        await core.AddScriptToExecuteOnDocumentCreatedAsync(Keys);
        if (wanted is not null) Go(wanted);
    }

    private static string Words(CoreWebView2WebErrorStatus status) => status switch
    {
        CoreWebView2WebErrorStatus.HostNameNotResolved => "The host name was not found.",
        CoreWebView2WebErrorStatus.CannotConnect or CoreWebView2WebErrorStatus.ServerUnreachable => "The server could not be reached.",
        CoreWebView2WebErrorStatus.ConnectionAborted or CoreWebView2WebErrorStatus.ConnectionReset or CoreWebView2WebErrorStatus.Disconnected => "The connection was lost.",
        CoreWebView2WebErrorStatus.Timeout => "The server took too long to answer.",
        CoreWebView2WebErrorStatus.CertificateCommonNameIsIncorrect or CoreWebView2WebErrorStatus.CertificateExpired or CoreWebView2WebErrorStatus.CertificateIsInvalid or CoreWebView2WebErrorStatus.CertificateRevoked
            or CoreWebView2WebErrorStatus.ClientCertificateContainsErrors => "The certificate of the site is not valid.",
        _ => "The page could not be loaded.",
    };

    private void Said(string what)
    {
        switch (what)
        {
            case "release": TakeKeyboard(false); break;
            case "ctrl+r": Command?.Invoke("preview.refresh"); break;
            case "ctrl+l": Command?.Invoke("preview.focusUrl"); break;
            case "ctrl+f": Command?.Invoke("preview.find"); break;
            case "ctrl+0": Command?.Invoke("preview.resetZoom"); break;
            case "ctrl+-": Command?.Invoke("preview.zoomOut"); break;
            case "ctrl+=" or "ctrl++": Command?.Invoke("preview.zoomIn"); break;
        }
    }

    /// <summary>The page prefers the colors of the app, unless the setting names others.</summary>
    private void Paint()
    {
        if (core is null) return;
        var dark = Rust.BrowserTabDefaults(services.Prefs.State, Tokens.Dark).dark;
        try { core.Profile.PreferredColorScheme = dark ? CoreWebView2PreferredColorScheme.Dark : CoreWebView2PreferredColorScheme.Light; }
        catch (COMException) { }
    }

    private void Go(string url)
    {
        asked = true;
        try { core!.Navigate(url); }
        catch (Exception e) when (e is COMException or ArgumentException) { Failed?.Invoke(Words(CoreWebView2WebErrorStatus.Unknown)); }
    }

    public void Open(string url)
    {
        wanted = url;
        if (core is not null) Go(url);
    }

    public void Reload(bool ignoreCache)
    {
        if (core is null) return;
        asked = true;
        // After a page that did not load, the web view has a page of its own.
        if (core.Source != wanted && core.Source.StartsWith("chrome-error", StringComparison.Ordinal) && wanted is not null) Go(wanted);
        else if (ignoreCache) _ = core.CallDevToolsProtocolMethodAsync("Page.reload", """{"ignoreCache":true}""");
        else core.Reload();
    }

    public void SetZoom(double value)
    {
        zoom = value;
        _ = ZoomAsync();
    }

    /// <summary>The control gives no zoom of its own: the document takes it.</summary>
    private async Task ZoomAsync()
    {
        if (core is null) return;
        try { await core.ExecuteScriptAsync($"document.documentElement&&(document.documentElement.style.zoom='{zoom.ToString(System.Globalization.CultureInfo.InvariantCulture)}')"); }
        catch (Exception e) when (e is COMException or InvalidOperationException) { }
    }

    public void SetMuted(bool on)
    {
        muted = on;
        if (core is not null) core.IsMuted = on;
    }

    public async Task<bool?> FindAsync(string text, bool backwards)
    {
        if (core is null) return null;
        try
        {
            var find = core.Find;
            var options = core.Environment.CreateFindOptions();
            (options.FindTerm, options.IsCaseSensitive, options.SuppressDefaultFindDialog, options.ShouldHighlightAllMatches) = (text, false, true, true);
            if (searched != text) { find.Stop(); await find.StartAsync(options); searched = text; if (backwards) find.FindPrevious(); }
            else if (backwards) find.FindPrevious();
            else find.FindNext();
            return find.MatchCount > 0;
        }
        catch (Exception e) when (e is COMException or NotImplementedException or InvalidCastException) { services.Log($"browser find: {e.HResult:X8}"); return null; }
    }

    private string? searched;

    public void EndFind()
    {
        searched = null;
        try { core?.Find.Stop(); }
        catch (Exception e) when (e is COMException or NotImplementedException or InvalidCastException) { }
    }

    public async Task<byte[]?> CaptureAsync()
    {
        if (core is null) return null;
        try
        {
            using var stream = new InMemoryRandomAccessStream();
            await core.CapturePreviewAsync(CoreWebView2CapturePreviewImageFormat.Png, stream);
            var png = await Bytes(stream);
            return Drawing?.Invoke() is { } drawing ? await PageRecorder.OverAsync(png, drawing) : png;
        }
        catch (Exception e) when (e is COMException or InvalidOperationException) { return null; }
    }

    internal static async Task<byte[]> Bytes(IRandomAccessStream stream)
    {
        var data = new byte[stream.Size];
        stream.Seek(0);
        using var reader = new DataReader(stream.GetInputStreamAt(0));
        await reader.LoadAsync((uint)data.Length);
        reader.ReadBytes(data);
        return data;
    }

    public async Task ClearAsync(bool cookies)
    {
        if (core is null) return;
        try
        {
            if (cookies) core.CookieManager.DeleteAllCookies();
            else await core.Profile.ClearBrowsingDataAsync(CoreWebView2BrowsingDataKinds.DiskCache | CoreWebView2BrowsingDataKinds.CacheStorage);
        }
        catch (COMException e) { services.Log($"browser data: {e.HResult:X8}"); }
    }

    public async Task<bool> StartRecordingAsync(string file, int framesPerSecond)
    {
        if (core is null || recorder is not null) return false;
        recorder = await PageRecorder.StartAsync(core, view.ActualWidth * view.XamlRoot.RasterizationScale, view.ActualHeight * view.XamlRoot.RasterizationScale, file, framesPerSecond, services.Log);
        return recorder is not null;
    }

    public async Task<bool> StopRecordingAsync()
    {
        if (recorder is not { } r) return false;
        recorder = null;
        return await r.StopAsync();
    }

    public void TakeKeyboard(bool on)
    {
        if (on) view.Focus(FocusState.Programmatic);
        else services.Commands.Run("preview.focusUrl");
    }

    /// <summary>The page ends with the panel: its sound, its film, its process.</summary>
    public void Close()
    {
        _ = StopRecordingAsync();
        view.Close();
    }
}
