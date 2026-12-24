using System.Text.Json;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Notices;

/// <summary>What the notices ask of Windows: notifications, sound, badge, whether somebody is there.</summary>
public interface INoticeSystem
{
    /// <summary>False: the user turned the notifications of the app off in Windows.</summary>
    bool Allowed { get; }

    /// <summary>The window is in front, and the keyboard or the mouse was used in the last two minutes.</summary>
    bool Active { get; }

    internal void Show(SystemNotice notice, IReadOnlyList<SystemNoticeButton> buttons);

    /// <summary>Takes notifications back.</summary>
    void Withdraw(IReadOnlyList<string> ids);
    void PlaySound();

    /// <summary>Unread notices on the icon of the taskbar; 0: none.</summary>
    void Badge(uint count);
    void OpenSettings();

    /// <summary>Asks the owner of the PC (Windows Hello, or the password). False: not confirmed.</summary>
    Task<bool> ConfirmOwnerAsync(string reason);

    void BringToFront();
}

/// <summary>
/// The notices of the app: threads and pull requests that changed, requests that wait for a person, their history,
/// their banners, the notifications of Windows, the other devices (ThreadNotifier, NoticeCenter, AppNoticeCenter). What
/// shows where is decided by the core (<c>logic/notices</c>); this class feeds it and does what it answers. Lives on the
/// UI thread.
/// </summary>
public sealed class NoticesModel : IDisposable
{
    public const string ModeKey = "pref.threadNotifications", InAppKey = "pref.inAppNotifications", BadgeKey = "pref.notify.dockBadge";
    private static readonly TimeSpan FirstPullRequests = TimeSpan.FromSeconds(20), PullRequestsEvery = TimeSpan.FromMinutes(5);

    private readonly AppModel app;
    private readonly INoticeSystem system;
    private readonly TimeProvider time;
    private readonly NoticeCenter center;
    private readonly ThreadNoticeWatcher threads = new([]);
    private readonly PullRequestNoticeWatcher pullRequests = new();
    private readonly CancellationTokenSource stop = new();
    private readonly IPresence presence;
    private ITimer? expiry;
    private bool remotePush, disposed;
    private Task submitting = Task.CompletedTask;

    public NoticesModel(AppModel app, INoticeSystem system, TimeProvider? time = null)
    {
        (this.app, this.system, this.time) = (app, system, time ?? TimeProvider.System);
        center = new NoticeCenter(app.Prefs.State);
        presence = app.Core.MakePresence(app.Prefs.State);
        Requests = new RequestNotices(app, system, () => Now, Tell);
        app.Facts.Changed += Look;
        app.Shell.ThreadChanged += (_, _) => Seen();
        app.Prefs.Changed += key => { if (key == BadgeKey || key == ModeKey) app.Post(() => { ShowBadge(); Changed?.Invoke(); }); };
        ShowBadge();
    }

    private long Now => time.GetUtcNow().ToUnixTimeMilliseconds();

    /// <summary>Banners, history or requests changed.</summary>
    public event Action? Changed;

    /// <summary>The requests with buttons: a device, a connection, a bot.</summary>
    public RequestNotices Requests { get; }

    /// <summary>The panel under the bell.</summary>
    public bool InboxOpen { get; private set; }

    internal IReadOnlyList<NoticeRecord> History => center.History();
    internal IReadOnlyList<NoticeBanner> Banners => center.Banners();
    internal IReadOnlyList<NoticeRecord> OpenRequests => center.OpenRequests();
    public uint Unread => center.UnreadCount();

    /// <summary>The number on the bell: what waits for a person.</summary>
    public uint NeedsYou => Requests.NeedsYou((uint)center.OpenRequests().Count);

    /// <summary>The other devices that are signed in to this daemon.</summary>
    internal IReadOnlyList<NoticePeer> Peers { get; private set; } = [];

    /// <summary>
    /// The area bots shapes the notice of a bot ("Ops needs you", "✦ Ops"); null from it: the notice stays silent.
    /// </summary>
    internal Func<NoticeDraft, Task<NoticeDraft?>>? Shape { get; set; }

    public bool SystemAllowed => system.Allowed;

    public void OpenSystemSettings() => system.OpenSettings();

    // The start

    /// <summary>Starts what repeats: the presence, the pull requests, the requests of devices.</summary>
    public void Start()
    {
        _ = PresenceLoopAsync();
        _ = PullRequestLoopAsync();
        Requests.Start(stop.Token);
    }

    public void Dispose()
    {
        disposed = true;
        stop.Cancel();
        expiry?.Dispose();
    }

    // Preferences

    public string Mode => app.Prefs.Text(ModeKey);
    public static bool ShowsBanner(string mode) => mode is "notifications" or "notifications-and-sound";
    public static bool PlaysSound(string mode) => mode is "sound" or "notifications-and-sound";

    /// <summary>The mode with its sound on or off: the notifications stay as they are.</summary>
    public static string WithSound(string mode, bool sound) => (ShowsBanner(mode), sound) switch
    {
        (true, true) => "notifications-and-sound", (true, false) => "notifications", (false, true) => "sound", _ => "off",
    };

    private NoticePreferences Preferences()
    {
        var disabled = Rust.NoticeSettings().Where(s => !app.Prefs.Bool(s.key)).Select(s => s.setting).ToList();
        // A daemon that pushes to the phones alerts for the threads while this app is behind.
        return new(disabled, ShowsBanner(Mode), PlaysSound(Mode), app.Prefs.Bool(InAppKey), [], [], [], []) { remoteCategories = remotePush && RemoteCategories is { } r ? [.. r] : [] };
    }

    /// <summary>What a push of the daemon brings to this device: nothing on Windows, which has no push channel yet.</summary>
    internal IReadOnlyList<NoticeCategory>? RemoteCategories { get; set; }

    private NoticeContext Context() => new(system.Active, app.Shell.Page is null ? app.Shell.ThreadId : null, [], false);

    // Threads

    private void Look()
    {
        // Before the first list of the daemon, every thread would look gone.
        if (disposed || app.Core.Shell is null || app.Core.Connection != CoreConnection.Online) return;
        List<NoticeThread> list = [.. app.Facts.Threads.Select(t => new NoticeThread(t.id, t.projectId, t.title, t.status, t.runId, t.pendingApprovals, t.pendingRequestKind, t.runErrorMessage, t.runDurationMs,
            t.parentThreadId is not null && !t.isSideChat))];
        var change = threads.Update(list);
        if (change.resolved.Count > 0) Do(center.Resolve(change.resolved));
        // Answered elsewhere, or while the app was closed.
        Do(center.ReconcileRequests(list));
        if (change.drafts.Count > 0) _ = SubmitAsync(change.drafts);
    }

    /// <summary>Submits notices one list after the other: a presence that is asked first must not change their order.</summary>
    internal Task SubmitAsync(IReadOnlyList<NoticeDraft> drafts)
    {
        var before = submitting;
        return submitting = RunAsync();

        async Task RunAsync()
        {
            await before;
            // Is the user at another device right now?
            if (!system.Active) Take(await presence.RefreshAsync(Now));
            foreach (var d in drafts)
            {
                var shaped = Shape is { } shape ? await shape(d) : d;
                if (shaped is null || disposed) continue;
                Do(center.Submit(shaped, Preferences(), Context(), true, Now));
            }
        }
    }

    /// <summary>The thread on screen is read, here and on the other devices.</summary>
    private void Seen()
    {
        if (system.Active && app.Shell is { ThreadId: { } id, Page: null }) Do(center.ThreadReadHere(id));
        _ = ReportAsync(false);
    }

    /// <summary>The window came to the front or went behind.</summary>
    public void ActivationChanged() => Seen();

    // Pull requests

    private async Task PullRequestLoopAsync()
    {
        try
        {
            await Task.Delay(FirstPullRequests, time, stop.Token);
            while (true)
            {
                await ReadPullRequestsAsync();
                await Task.Delay(PullRequestsEvery, time, stop.Token);
            }
        }
        catch (OperationCanceledException) { }
    }

    /// <summary>The list the daemon has: it asks no forge for it.</summary>
    internal async Task ReadPullRequestsAsync()
    {
        if (app.Core.Connection != CoreConnection.Online) return;
        var answer = await app.Core.GetAsync("/api/mobile/pull-requests?state=open&limit=30");
        if (disposed || answer.Json is not { ValueKind: JsonValueKind.Object } list || !list.TryGetProperty("items", out var items) || items.ValueKind != JsonValueKind.Array) return;
        static string? Text(JsonElement o, string name) => o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        var viewer = Text(list, "viewer");
        var found = new List<NoticePullRequest>();
        foreach (var p in items.EnumerateArray())
        {
            if (Text(p, "repository") is not { } repository || !p.TryGetProperty("number", out var n) || !n.TryGetUInt64(out var number)) continue;
            found.Add(new(repository, number, Text(p, "title") ?? "", Text(p, "project_id"), Text(p, "checks_state"), Text(p, "review_decision"), viewer is not null && Text(p, "author") == viewer,
                p.TryGetProperty("viewer_review_requested", out var asked) && asked.ValueKind == JsonValueKind.True));
        }
        if (pullRequests.Update(found) is { Count: > 0 } drafts) await SubmitAsync(drafts);
    }

    // The other devices

    private async Task PresenceLoopAsync()
    {
        try
        {
            while (true)
            {
                await ReportAsync(true);
                await Task.Delay(TimeSpan.FromSeconds(30), time, stop.Token);
            }
        }
        catch (OperationCanceledException) { }
    }

    private async Task ReportAsync(bool heartbeat)
    {
        if (disposed || app.Core.Connection != CoreConnection.Online) return;
        Take(await presence.ReportAsync(system.Active, app.Shell.Page is null ? app.Shell.ThreadId : null, heartbeat, Now));
    }

    private void Take(PresenceUpdate? update)
    {
        if (update is null || disposed) return;
        remotePush = update.remotePush;
        center.SetPeers(update.peers);
        foreach (var read in update.reads) Do(center.ThreadReadElsewhere(read.threadId, read.atMs));
        if (Peers.SequenceEqual(update.peers)) return;
        Peers = update.peers;
        Changed?.Invoke();
    }

    // What a person does

    /// <summary>Opens the thread of a notice; it is read.</summary>
    internal void Open(NoticeRecord record)
    {
        InboxOpen = false;
        Do(center.SetRead(record.key, true));
        if (record.threadId is { } id) OpenThread(id);
    }

    /// <summary>A click on a notification of Windows.</summary>
    public void OpenFromSystem(string key, string? threadId)
    {
        system.BringToFront();
        if (clicks.Remove(key, out var open)) { app.Shell.Overlays.Close(OverlayIds.Settings); open(); return; }
        Do(center.SetRead(key, true));
        if (threadId is { Length: > 0 }) OpenThread(threadId);
        else ShowInbox(true);
    }

    private readonly Dictionary<string, Action> clicks = [];

    /// <summary>A notification of Windows of another area (a night that ended, a page that waits); <paramref name="open"/>: its click.</summary>
    public void Announce(string id, string title, string body, bool sound, Action open)
    {
        clicks[id] = open;
        system.Show(new SystemNotice(id, title, body, "", "", null, sound, NoticeInterruption.Active), []);
    }

    private void OpenThread(string id)
    {
        app.Shell.Overlays.Close(OverlayIds.Settings);
        app.Shell.Open(id);
    }

    internal void CloseBanner(NoticeRecord record) => Do(center.DismissBanner(record.key, null));

    /// <summary>"Mute this notice for 1 hour".</summary>
    internal void MuteForAnHour(NoticeRecord record) => Do(center.DismissBanner(record.key, new NoticeDismissal(DismissalScope.Key, record.key, Now + 3_600_000)));

    /// <summary>"Don't notify for this thread", for good; again with <see cref="Unsilence"/>.</summary>
    internal void Silence(NoticeRecord record)
    {
        if (record.threadId is { } id) Do(center.DismissBanner(record.key, new NoticeDismissal(DismissalScope.Thread, id, null)));
    }

    internal void Unsilence(string threadId) => Do(center.RemoveDismissal(DismissalScope.Thread, threadId));

    internal bool IsSilenced(string threadId) => center.IsThreadDismissed(threadId, Now);

    internal void SetRead(NoticeRecord record, bool read) => Do(center.SetRead(record.key, read));

    internal void Remove(NoticeRecord record) => Do(center.Remove(record.key));

    public void MarkAllRead() => Do(center.MarkAllRead());

    public void ClearHistory() => Do(center.ClearHistory());

    /// <summary>"Clear recent" of the inbox: the answered requests and the history.</summary>
    public void ClearRecent()
    {
        Requests.ClearRecent();
        ClearHistory();
    }

    public void ShowInbox(bool open)
    {
        if (InboxOpen == open) return;
        InboxOpen = open;
        Tell();
    }

    // Effects

    private void Do(NoticeEffects e)
    {
        if (e.withdraw.Count > 0) system.Withdraw(e.withdraw);
        if (e.system is { } notice) system.Show(notice, []);
        if (e.playSound) system.PlaySound();
        if (e.tellRead is { } id) _ = presence.TellReadAsync(id);
        expiry?.Dispose();
        expiry = e.nextExpiryMs is { } at ? time.CreateTimer(_ => app.Post(() => { if (!disposed) Do(center.Expire(Now)); }), null, TimeSpan.FromMilliseconds(Math.Max(50, at - Now)), Timeout.InfiniteTimeSpan) : null;
        ShowBadge();
        Tell();
    }

    private void Tell() => Changed?.Invoke();

    private void ShowBadge() => system.Badge(app.Prefs.Bool(BadgeKey) ? center.UnreadCount() : 0);
}
