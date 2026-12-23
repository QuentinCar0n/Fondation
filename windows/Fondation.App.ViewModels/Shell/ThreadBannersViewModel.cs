using System.Collections.ObjectModel;
using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Shell;

/// <summary>
/// The banners above the composer. Which show, in what order and with what words is the core's rule
/// (<c>logic/shell/banners</c>); this class gathers the facts and does what a button names. Lives on the UI thread.
/// </summary>
public sealed class ThreadBannersViewModel(
    ICoreClient core, ShellViewModel shell, MachineFacts facts, ToastCenter toasts, Action<string> openSettings, Func<string, bool> copy)
{
    // Asked for on this device, while the app runs.
    private readonly Dictionary<string, long> stopAsked = [];
    private readonly HashSet<string> dismissed = [], forcing = [];

    internal IReadOnlyList<ThreadBanner> Banners { get; private set; } = [];

    /// <summary>The message of the last send that failed, for its thread.</summary>
    public (string ThreadId, string Message, bool Blocked)? SendFailure { get; set; }

    /// <summary>Children whose request already shows above the composer: the thread area fills it.</summary>
    public HashSet<string> ShownInline { get; } = [];

    public event Action? Changed;

    /// <summary>How often to call <see cref="Refresh"/> while nothing changes; zero: never.</summary>
    public TimeSpan Clock { get; private set; }

    public static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    public void StopAsked(string threadId)
    {
        stopAsked[threadId] = Now;
        Refresh();
    }

    public void Refresh()
    {
        var next = new List<ThreadBanner>();
        if (facts.Machine is { } m && Rust.DaemonFit(m.Protocol, m.MinProtocol) != DaemonFit.Fits)
        {
            next.Add(Rust.VersionBanner(m.Name.Length > 0 ? m.Name : Texts.Connection_ThisPc, m.Version, m.Protocol));
        }
        Clock = TimeSpan.Zero;
        if (facts.Thread(shell.ThreadId) is { } t)
        {
            if (stopAsked.ContainsKey(t.Id) && !ThreadStatuses.IsWorking(t.RunKind) && !forcing.Contains(t.Id)) stopAsked.Remove(t.Id);
            var f = Facts(t);
            next.AddRange(Rust.ThreadBanners(f));
            Clock = TimeSpan.FromSeconds(Rust.BannerClockSeconds(f));
        }
        next.RemoveAll(b => dismissed.Contains(b.id));
        Banners = next;
        Changed?.Invoke();
    }

    internal void Dismiss(ThreadBanner banner)
    {
        if (banner.id.StartsWith("send:", StringComparison.Ordinal)) SendFailure = null;
        else dismissed.Add(banner.id);
        Refresh();
    }

    internal async Task RunAsync(BannerAction action)
    {
        if (shell.ThreadId is not { } id) return;
        switch (action.verb)
        {
            case BannerVerb.OpenProviders: openSettings("providers"); break;
            case BannerVerb.OpenEnvironments: openSettings("connections"); break;
            case BannerVerb.Disconnect: shell.Disconnect(); break;
            case BannerVerb.RefreshShell: await facts.RefreshAsync(); break;
            case BannerVerb.OpenThread: shell.Open(action.argument); break;
            case BannerVerb.Wake: await Snooze(id, null); break;
            case BannerVerb.SnoozeUntil: await Snooze(id, long.Parse(action.argument)); break;
            case BannerVerb.Unsettle: await Dispatch(new { type = "settle_thread", thread_id = id, settled = false }); break;
            case BannerVerb.ResumeAtReset: await AutoResume(id, true); break;
            case BannerVerb.CancelAutoResume: await AutoResume(id, false); break;
            case BannerVerb.ResumeNow: await Dispatch(ThreadActions.Turn(id, "Continue")); break;
            case BannerVerb.ForceStop: await ForceStop(id); break;
            case BannerVerb.ContinueWithAccount:
                if (!(await core.PostAsync($"/api/threads/{id}/continue-with", new { account_id = action.argument })).Ok)
                {
                    toasts.Show(ToastKind.Error, Texts.Banner_ContinueFailed.Fill(("label", action.title.Replace("Continue with ", ""))));
                }
                break;
            case BannerVerb.CopyLimitRequest:
                var message = facts.Thread(id)?.RunText("message") ?? "";
                if (copy(Rust.LimitRequestText(shell.MachineName, id, message)))
                {
                    toasts.Show(ToastKind.Success, Texts.Banner_RequestCopied, Texts.Banner_RequestCopiedDetail);
                }
                break;
        }
        Refresh();
    }

    private async Task ForceStop(string id)
    {
        if (!forcing.Add(id)) return;
        Refresh();
        var answer = await core.PostAsync("/api/shell/force-stop", new { thread_id = id });
        forcing.Remove(id);
        stopAsked.Remove(id);
        if (!answer.Ok) toasts.Show(ToastKind.Error, Texts.Banner_ForceStopFailed, Texts.Banner_ForceStopFailedDetail);
    }

    private Task Snooze(string id, long? until) => Dispatch(new { type = "snooze_thread", thread_id = id, snoozed_until_ms = until });

    private async Task AutoResume(string id, bool on)
    {
        var answer = await core.PostAsync("/api/shell/usage-limit/auto-resume", new { thread_id = id, auto_resume = on });
        if (!answer.Ok) toasts.Show(ToastKind.Error, Texts.Banner_AutoResumeFailed);
    }

    private async Task Dispatch(object command)
    {
        var answer = await core.DispatchAsync(command);
        if (!answer.Ok) toasts.Show(ToastKind.Error, Texts.Thread_PinFailed, Rust.ActionFailureText((ushort)answer.Status, answer.Body));
    }

    private BannerFacts Facts(ThreadFacts t)
    {
        var reset = t.RunNumber("reset_at_ms") is > 0 and var r ? r : (long?)null;
        var failure = SendFailure is { } s && s.ThreadId == t.Id ? SendFailure : null;
        return new BannerFacts(
            nowMs: Now, threadId: t.Id, runKind: t.RunKind, runId: t.RunText("run_id") ?? "", runCode: t.RunText("code"), runMessage: t.RunText("message"),
            errorInTimeline: t.RunText("message") is { } said && core.Timeline(t.Id).Any(i => i.Text == said),
            agent: facts.ProviderLabel(t.Provider), snoozedUntilMs: t.SnoozedUntilMs, settledAtMs: t.SettledAtMs, linkOrigin: t.LinkOrigin,
            stopRequestedMs: stopAsked.TryGetValue(t.Id, out var asked) ? asked : null, forceStopping: forcing.Contains(t.Id),
            resetAtMs: reset, resetText: reset is { } at ? ResetText(at) : "", autoResume: t.RunIs("auto_resume"), accounts: [],
            children: [.. facts.Threads.Where(c => c.ParentId == t.Id && (c.PendingApprovals > 0 || c.RunKind == "awaiting_input") && !ShownInline.Contains(c.Id))
                .Select(c => new WaitingChild(c.Id, c.Title, c.IsSideChat, c.PendingApprovals > 0))],
            sendFailure: failure?.Message, sendBlocked: failure?.Blocked == true);
    }

    /// <summary>"at 3:04 PM", "Jan 5 at 3:04 PM", in the clock of Windows.</summary>
    internal static string ResetText(long at)
    {
        var time = DateTimeOffset.FromUnixTimeMilliseconds(at).ToLocalTime();
        var clock = time.ToString("t", System.Globalization.CultureInfo.CurrentCulture);
        return time.Date == DateTime.Today
            ? $"at {clock}"
            : $"{time.ToString("MMM d", System.Globalization.CultureInfo.InvariantCulture)} at {clock}";
    }
}
