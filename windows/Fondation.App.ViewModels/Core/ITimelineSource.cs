using uniffi.fondation_client_core;

namespace Fondation.App.Core;

/// <summary>What the page of a thread asks of the core, beside <see cref="ICoreClient"/>: rows, pages, files.</summary>
internal interface ITimelineSource
{
    /// <summary>Brings the model up to date with the open thread. Off the UI thread.</summary>
    TimelineFeed Feed(string threadId, TimelineModel model);

    /// <summary>The fields of an item, for the cards of the other areas.</summary>
    ItemDetails? Details(string threadId, string itemId);

    /// <summary>The thread as its page has it: also a settled one, which the shell does not list.</summary>
    ThreadView? Thread(string threadId);

    Task LoadEarlierAsync(string threadId);
    Task LoadAroundAsync(string threadId, ulong ordinal);

    /// <summary>The turns missing before this item, 200 at a time.</summary>
    Task LoadGapAsync(string threadId, string itemId);

    /// <summary>Bytes of a route: an image, an attachment. The status is 0 without an answer.</summary>
    Task<(int Status, byte[] Body, string Mime)> BytesAsync(string path, Action<ulong, ulong?>? progress = null, CancellationToken stop = default);

    /// <summary>Which events of the daemon come as <see cref="CoreEvent.Stream"/>: added to those asked before.</summary>
    void Listen(params string[] names);
}
