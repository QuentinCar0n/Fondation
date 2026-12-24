using System.Net.Sockets;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Browser;

/// <summary>
/// The tabs of the machine's browser, which its agents drive: which one the panel shows, when an agent opens one, the pages
/// that wait for a person (ServerBrowserPanel.swift, BrowserInterventionNotifier). Lives on the UI thread.
/// </summary>
public sealed class ServerBrowserModel
{
    private readonly AppModel app;
    private readonly Action<string, string, string, Action>? notify;
    private readonly List<string> closing = [];
    private PreviewTabWatch watch = new();
    private BrowserInterventions interventions = new();
    private List<PreviewTab> tabs = [];

    /// <param name="notify">Shows a notification of Windows: its id, its title, its text, what a click does.</param>
    public ServerBrowserModel(AppModel app, Action<string, string, string, Action>? notify = null)
    {
        (this.app, this.notify) = (app, notify);
        app.Shell.ThreadChanged += (_, _) => Changed?.Invoke();
    }

    public event Action? Changed;

    /// <summary>The tab that "Take control" of a card, or an agent, asked for.</summary>
    public string? Requested { get; private set; }

    /// <summary>The pages that wait for a person.</summary>
    public IReadOnlyList<string> Pending { get; private set; } = [];

    /// <summary>The tab to show; null: the browser of this PC shows.</summary>
    internal PreviewTab? Shown => Rust.ShownPreviewTab(tabs, Requested, app.Shell.ThreadId);

    internal IReadOnlyList<PreviewTab> OfAgent => Rust.AgentPreviewTabs(tabs, app.Shell.ThreadId);

    /// <summary>Follows both lists for as long as the app runs.</summary>
    public void Start(CancellationToken stop)
    {
        _ = ListWatch.FollowAsync(app.Core, "/api/preview", 1_500, TakeTabs, stop);
        _ = ListWatch.FollowAsync(app.Core, "/api/preview-stream/interventions", 4_000, TakeInterventions, stop);
    }

    internal void TakeTabs(string body, bool first)
    {
        if (Rust.PreviewTabs(body) is not { } list) return;
        if (first) watch = new();
        tabs = list;
        // An agent opened a page for the open thread: the panel shows it.
        if (watch.Apply(list, app.Shell.ThreadId) is { } opened) Show(opened);
        Changed?.Invoke();
    }

    internal void TakeInterventions(string body, bool first)
    {
        if (first) interventions = new();
        var titles = new Dictionary<string, string>();
        foreach (var t in app.Facts.Threads) titles[t.id] = t.title;
        if (interventions.Apply(body, titles) is not { } needs) return;
        Pending = needs.pending;
        foreach (var n in needs.notices)
        {
            notify?.Invoke(n.id, n.title, n.body, () =>
            {
                if (n.threadId.Length > 0) app.Shell.Open(n.threadId);
                Show(n.tabId);
            });
        }
        Changed?.Invoke();
    }

    /// <summary>Opens the browser of the panel on this tab of the machine.</summary>
    public void Show(string tab)
    {
        Requested = tab.Length == 0 ? null : tab;
        app.Shell.Panel = app.Shell.Panel.OpenTab("browser");
        Changed?.Invoke();
    }

    private string Viewer
    {
        get
        {
            try { return Rust.PreviewViewerId(app.Prefs.State, "win"); }
            catch (StateException) { return "win:unknown"; }
        }
    }

    internal PreviewOptions Options(PreviewTab tab) => new(tab.threadId ?? "", tab.id, Viewer);

    /// <summary>"Take control" and "Hand back" of the card of a page that waits.</summary>
    public async Task ControlAsync(string tab, bool take)
    {
        if (take) Show(tab);
        var answer = await app.Core.PostAsync($"/api/preview/{Uri.EscapeDataString(tab)}/control", new { action = take ? "take" : "release", viewer = Viewer });
        if (!answer.Ok) app.Toasts.Show(ToastKind.Error, take ? Texts.Browser_TakeFailed : Texts.Browser_ReleaseFailed, answer.Failure);
    }

    /// <summary>"Close agent browsers".</summary>
    public async Task CloseAgentAsync()
    {
        foreach (var t in OfAgent)
        {
            if (closing.Contains(t.id)) continue;
            closing.Add(t.id);
            var answer = await app.Core.RequestAsync("DELETE", $"/api/preview/{Uri.EscapeDataString(t.id)}");
            closing.Remove(t.id);
            if (!answer.Ok && answer.Status != 404) app.Toasts.Show(ToastKind.Error, Texts.Browser_CloseFailed, answer.Failure);
        }
        Requested = null;
        var list = await app.Core.GetAsync("/api/preview");
        if (list.Ok && Rust.PreviewTabs(list.Body) is { } now) tabs = now;
        Changed?.Invoke();
    }
}

/// <summary>
/// "Forward localhost:3000": a listener on this PC, on the loopback address only, that relays to the same port of the
/// machine (LocalPortForwards). They end with the app.
/// </summary>
public sealed class PortForwards
{
    private readonly Dictionary<int, TcpListener> active = [];

    public event Action? Changed;
    public bool Is(int port) => active.ContainsKey(port);

    public static string Unavailable(int port) => Texts.Browser_ForwardFailed.Fill(("port", port));

    /// <summary>Null when it runs, else why not.</summary>
    public async Task<string?> StartAsync(int port, string host)
    {
        // The other end must answer first: the relay would only refuse later.
        try
        {
            using var probe = new TcpClient();
            using var limit = new CancellationTokenSource(TimeSpan.FromSeconds(4));
            await probe.ConnectAsync(host, port, limit.Token);
        }
        catch (Exception e) when (e is SocketException or OperationCanceledException) { return Unavailable(port); }
        var listener = new TcpListener(System.Net.IPAddress.Loopback, port);
        try { listener.Start(); }
        catch (SocketException) { return Unavailable(port); }
        active[port] = listener;
        _ = AcceptAsync(listener, host, port);
        Changed?.Invoke();
        return null;
    }

    public void Stop(int port)
    {
        if (!active.Remove(port, out var listener)) return;
        listener.Stop();
        Changed?.Invoke();
    }

    private static async Task AcceptAsync(TcpListener listener, string host, int port)
    {
        try { while (true) _ = RelayAsync(await listener.AcceptTcpClientAsync().ConfigureAwait(false), host, port); }
        catch (Exception e) when (e is SocketException or ObjectDisposedException or InvalidOperationException) { }
    }

    private static async Task RelayAsync(TcpClient from, string host, int port)
    {
        using var inbound = from;
        using var outbound = new TcpClient();
        try
        {
            await outbound.ConnectAsync(host, port).ConfigureAwait(false);
            async Task Pipe(TcpClient a, TcpClient b)
            {
                await a.GetStream().CopyToAsync(b.GetStream(), 64 * 1024).ConfigureAwait(false);
                // This side has said all: the other may still answer.
                b.Client.Shutdown(SocketShutdown.Send);
            }
            await Task.WhenAll(Pipe(inbound, outbound), Pipe(outbound, inbound)).ConfigureAwait(false);
        }
        catch (Exception e) when (e is SocketException or IOException or ObjectDisposedException or InvalidOperationException) { }
    }
}
