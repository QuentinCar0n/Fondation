using System.Diagnostics;
using Fondation.App.Core;
using Fondation.App.Git;
using uniffi.fondation_client_core;

namespace Fondation.App.Notices;

/// <summary>
/// The notices with buttons (AppNoticeCenter.swift): a device that wants to connect, a lost connection, and what the
/// other areas post (<see cref="Post"/>). The banner, the inbox and the notifications of Windows answer the same way,
/// once. Lives on the UI thread.
/// </summary>
public sealed class RequestNotices
{
    private static readonly TimeSpan LostAfter = TimeSpan.FromMilliseconds(4_000);

    /// <summary>A ulong by its type: a plain number would be taken for the address of an object of the core.</summary>
    private const ulong RetryMs = 3_000;
    private readonly AppModel app;
    private readonly INoticeSystem system;
    private readonly Func<long> now;
    private readonly Action tell;
    private readonly AppNoticeCenter center = new();
    private readonly Dictionary<string, Func<string, Task<bool>>> handlers = [];
    private readonly Dictionary<AppNoticeKind, AppNoticeKindInfo> kinds = Rust.AppNoticeKinds().ToDictionary(k => k.kind);
    private readonly HashSet<string> pairing = [];
    private readonly string connection = Rust.AppNoticeId(AppNoticeSource.Connection, "current");
    private CancellationTokenSource? lost, expiring;
    private bool connected = true;

    internal RequestNotices(AppModel app, INoticeSystem system, Func<long> now, Action tell)
    {
        (this.app, this.system, this.now, this.tell) = (app, system, now, tell);
        app.Core.Event += e => { if (e is CoreEvent.ConnectionChanged) app.Post(Follow); };
    }

    /// <summary>How long a connection may be lost before it is said; a test makes it short.</summary>
    internal TimeSpan Patience { get; set; } = LostAfter;

    internal IReadOnlyList<AppNotice> Pending => center.Pending();
    internal IReadOnlyList<AppNotice> Recent => center.Recent();

    /// <summary>The oldest first: that one shows at the top of the window.</summary>
    internal IReadOnlyList<AppNotice> Banners => center.Banners();

    internal AppNoticeKindInfo KindOf(AppNotice notice) => kinds[notice.kind];

    /// <summary>Why the last answer did not go through, or null.</summary>
    internal string? ErrorOf(AppNotice notice) => center.AnswerError(notice.id);

    internal bool IsAnswering(AppNotice notice) => center.IsAnswering(notice.id);

    internal uint NeedsYou(uint openRequests) => center.NeedsYouCount(openRequests);

    /// <summary>Posts a notice, or brings the one of the same id up to date.</summary>
    /// <param name="notice">Made with <c>Rust.NewAppNotice</c> or a rule of the core.</param>
    /// <param name="answer">Runs the action of a button; true: it went through and the notice closes.</param>
    internal void Post(AppNotice notice, Func<string, Task<bool>>? answer = null)
    {
        if (answer is not null) handlers[notice.id] = answer;
        var effects = center.Post(notice, answer is not null);
        Do(effects, notice);
        if (effects.earlyAction is { } action) _ = AnswerAsync(notice.id, action);
    }

    /// <summary>Answered elsewhere, or its condition cleared.</summary>
    internal void Withdraw(string id, bool expired = false) => Do(center.Withdraw(id, expired, now()));

    /// <summary>A button of the banner or of the inbox.</summary>
    internal async Task AnswerAsync(string id, string action)
    {
        switch (center.BeginAnswer(id, action, now()))
        {
            case AnswerStep.Closed closed: Do(closed.effects); return;
            case AnswerStep.Run run:
                tell();
                if (run.confirm is { } reason && !await system.ConfirmOwnerAsync(reason.OnPc()))
                {
                    center.AnswerNotConfirmed(id);
                    tell();
                    return;
                }
                var through = handlers.TryGetValue(id, out var handler) && await handler(action);
                Do(center.FinishAnswer(id, action, through, now()));
                return;
        }
    }

    /// <summary>A click on a notification of Windows. <paramref name="button"/>: null for a click beside the buttons. True: the inbox opens.</summary>
    public bool FromSystem(string id, string? button)
    {
        switch (center.SystemResponse(id, button))
        {
            case SystemResponse.OpenInbox: return true;
            case SystemResponse.Answer a: _ = AnswerAsync(id, a.action); return false;
            default: return false;
        }
    }

    internal void HideBanner(string id)
    {
        center.HideBanner(id);
        tell();
    }

    internal void ClearRecent()
    {
        center.RemoveRecent(null);
        tell();
    }

    private void Do(AppNoticeEffects e, AppNotice? posted = null)
    {
        foreach (var id in e.withdraw) handlers.Remove(id);
        if (e.withdraw.Count > 0) system.Withdraw(e.withdraw);
        // In front, the banner of the window speaks.
        if (e.deliver is { } notice && posted is not null && !system.Active) system.Show(notice, kinds[posted.kind].systemButtons);
        expiring?.Cancel();
        if (e.nextExpiryMs is { } at) _ = ExpireAsync(TimeSpan.FromMilliseconds(Math.Max(50, at - now())), (expiring = new()).Token);
        tell();
    }

    private async Task ExpireAsync(TimeSpan after, CancellationToken stop)
    {
        try { await Task.Delay(after, stop); }
        catch (OperationCanceledException) { return; }
        app.Post(() => { if (!stop.IsCancellationRequested) Do(center.Expire(now())); });
    }

    // The connection

    /// <summary>A short cut is not worth a notice.</summary>
    private void Follow()
    {
        var online = app.Core.Connection == CoreConnection.Online;
        if (online == connected && lost is null) return;
        if (online)
        {
            connected = true;
            lost?.Cancel();
            lost = null;
            Withdraw(connection);
        }
        else if (lost is null) _ = LoseAsync((lost = new()).Token);
    }

    private async Task LoseAsync(CancellationToken stop)
    {
        try { await Task.Delay(Patience, stop); }
        catch (OperationCanceledException) { return; }
        app.Post(() =>
        {
            if (stop.IsCancellationRequested) return;
            connected = false;
            // Retry does not close it: the connection that is back does.
            Post(Rust.ConnectionLostNotice(app.Shell.MachineName, now()), action =>
            {
                if (action == "retry") app.Session.Retry();
                return Task.FromResult(false);
            });
        });
    }

    // Devices that want to connect to this PC

    internal void Start(CancellationToken stop) => _ = PairLoopAsync(stop);

    /// <summary>The daemon holds the request until its list changes.</summary>
    private async Task PairLoopAsync(CancellationToken stop)
    {
        var poll = new LongPoll(RetryMs);
        Uri? of = null;
        try
        {
            while (!stop.IsCancellationRequested)
            {
                if (app.Core.BaseUrl is not { } machine || app.Core.Connection != CoreConnection.Online)
                {
                    await Task.Delay(1_000, stop);
                    continue;
                }
                if (of != machine) (of, poll) = (machine, new LongPoll(RetryMs));
                var ask = poll.Next();
                if (ask.delayMs > 0) await Task.Delay(TimeSpan.FromMilliseconds(ask.delayMs), stop);
                var query = ask.query.Count == 0 ? "" : "?" + string.Join('&', ask.query.Select(q => $"{q.name}={q.value}"));
                var clock = Stopwatch.StartNew();
                var answer = await app.Core.BytesAsync("/api/pair/requests" + query, ask.etag ?? "", TimeSpan.FromMilliseconds(ask.timeoutMs));
                if (stop.IsCancellationRequested) return;
                if (poll.Answered((ushort)answer.Status, answer.ETag.Length > 0 ? answer.ETag : null, (ulong)clock.ElapsedMilliseconds)) TakePairs(System.Text.Encoding.UTF8.GetString(answer.Data ?? []));
            }
        }
        catch (OperationCanceledException) { }
    }

    internal void TakePairs(string body)
    {
        if (Rust.PairRequestNotices(body, app.Shell.MachineName, now()) is not { } notices) return;
        // Decided on another device, or too late.
        foreach (var gone in pairing.Except(notices.Select(n => n.id)).ToList()) Withdraw(gone);
        pairing.Clear();
        foreach (var n in notices)
        {
            pairing.Add(n.id);
            var request = n.id[(n.id.IndexOf(':') + 1)..];
            Post(n, async action => action is "approve" or "deny" && (await app.Core.RequestAsync("POST", $"/api/pair/requests/{Uri.EscapeDataString(request)}/{action}")).Status == 200);
        }
    }

    // The devices of the account

    private readonly HashSet<string> joining = [];

    /// <summary>
    /// The devices of the account, from the area that signs in to it, every 15 seconds: each one that waits is a notice.
    /// <paramref name="answer"/> approves (true) or denies one; the notice goes when it no longer waits.
    /// </summary>
    internal void TakeDevices(IReadOnlyList<AccountDevice> devices, Func<string, bool, Task<bool>> answer)
    {
        var waiting = devices.Where(d => d.status == "pending" && !d.isCurrent).ToList();
        var notices = waiting.Select(d => (Device: d, Notice: Rust.AccountDeviceNotice(d.id, d.name, d.approvalCode, d.createdAtMs ?? now()))).ToList();
        foreach (var gone in joining.Except(notices.Select(n => n.Notice.id)).ToList()) Withdraw(gone);
        joining.Clear();
        foreach (var (device, notice) in notices)
        {
            joining.Add(notice.id);
            Post(notice, async action => action is "approve" or "deny" && await answer(device.id, action == "approve"));
        }
    }
}
