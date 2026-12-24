using uniffi.fondation_client_core;

namespace Fondation.App.Core;

public sealed partial class CoreClient
{
    private readonly HashSet<string> listened = [];

    TimelineFeed ITimelineSource.Feed(string threadId, TimelineModel model) => client.FeedTimeline(threadId, model);

    ItemDetails? ITimelineSource.Details(string threadId, string itemId) => gone ? null : client.TimelineItem(threadId, itemId)?.details;

    ThreadView? ITimelineSource.Thread(string threadId) => gone ? null : client.ThreadPage(threadId)?.thread;

    Task ITimelineSource.LoadEarlierAsync(string threadId) => client.LoadEarlier(threadId);

    Task ITimelineSource.LoadAroundAsync(string threadId, ulong ordinal) => client.LoadAround(threadId, ordinal);

    Task ITimelineSource.LoadGapAsync(string threadId, string itemId) => client.LoadGap(threadId, itemId);

    void ITimelineSource.Listen(params string[] names)
    {
        lock (listened)
        {
            listened.UnionWith(names);
            client.SubscribeEvents([.. listened]);
        }
    }

    async Task<(int, byte[], string)> ITimelineSource.BytesAsync(string path, Action<ulong, ulong?>? progress, CancellationToken stop)
    {
        var (route, query) = Parts(path);
        using var transfer = new Transfer(progress is null ? null : new Received(progress));
        using var cancel = stop.Register(transfer.Cancel);
        var folder = Path.Combine(Path.GetTempPath(), "fondation-media");
        string? file = null;
        try
        {
            Directory.CreateDirectory(folder);
            var got = await client.RequestBytes(RequestMethod.Get, route, query, null, new BytesOptions(anyStatus: true, folder: folder), transfer).ConfigureAwait(false);
            file = got.filePath;
            var mime = got.headers.Find(h => h.name.Equals("content-type", StringComparison.OrdinalIgnoreCase))?.value ?? "";
            return (got.status, got.data ?? (file is null ? [] : await File.ReadAllBytesAsync(file, stop).ConfigureAwait(false)), mime);
        }
        catch (ClientException.Unauthorized) { return (401, [], ""); }
        catch (Exception e) when (e is ClientException or ObjectDisposedException or IOException or UnauthorizedAccessException) { return (0, [], ""); }
        finally
        {
            try { if (file is not null) File.Delete(file); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }

    private sealed class Received(Action<ulong, ulong?> tell) : TransferObserver
    {
        public void OnProgress(TransferPhase phase, ulong done, ulong? total) => tell(done, total);
    }
}
