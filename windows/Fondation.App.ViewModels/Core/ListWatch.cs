using System.Diagnostics;
using uniffi.fondation_client_core;

namespace Fondation.App.Core;

/// <summary>
/// Follows a small list of the daemon, which holds the request until the list changes (LongPoll of the core): the tabs of
/// its browser, the pages that wait for a person.
/// </summary>
internal static class ListWatch
{
    /// <param name="fallbackMs">The pace with a daemon that does not hold requests, and the wait after an error.</param>
    /// <param name="take">The new list, and whether it is the first one of this machine. Told where the call was made.</param>
    public static async Task FollowAsync(ICoreClient core, string path, ulong fallbackMs, Action<string, bool> take, CancellationToken stop)
    {
        var poll = new LongPoll(fallbackMs);
        Uri? of = null;
        var first = true;
        try
        {
            while (!stop.IsCancellationRequested)
            {
                if (core.BaseUrl is not { } machine || core.Connection != CoreConnection.Online)
                {
                    await Task.Delay(1_000, stop);
                    continue;
                }
                if (of != machine) (of, poll, first) = (machine, new LongPoll(fallbackMs), true);
                var ask = poll.Next();
                if (ask.delayMs > 0) await Task.Delay(TimeSpan.FromMilliseconds(ask.delayMs), stop);
                var query = ask.query.Count == 0 ? "" : "?" + string.Join('&', ask.query.Select(q => $"{q.name}={q.value}"));
                var clock = Stopwatch.StartNew();
                var answer = await core.BytesAsync(path + query, ask.etag ?? "", TimeSpan.FromMilliseconds(ask.timeoutMs));
                if (stop.IsCancellationRequested) return;
                if (!poll.Answered((ushort)answer.Status, answer.ETag.Length > 0 ? answer.ETag : null, (ulong)clock.ElapsedMilliseconds)) continue;
                take(System.Text.Encoding.UTF8.GetString(answer.Data ?? []), first);
                first = false;
            }
        }
        catch (OperationCanceledException) { }
    }
}
