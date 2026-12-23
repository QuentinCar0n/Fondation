using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Conversation;

/// <summary>An image of a message: its bytes, or why there are none.</summary>
internal sealed record MediaFile(string FileName, byte[]? Data)
{
    /// <summary>In pixels, when the host said it; 0: read the picture.</summary>
    public int Width { get; init; }
    public int Height { get; init; }

    /// <summary>The file on this PC, when it is there.</summary>
    public string? LocalPath { get; init; }

    /// <summary>A file of the machine of the daemon: it can be opened there.</summary>
    public string? HostPath { get; init; }
    public MarkdownMediaError? Error { get; init; }
}

/// <summary>What is known of a file of the host before its pixels.</summary>
internal sealed record MediaMeta(string Name, int Width, int Height, long Bytes, string Version, long ReadAt);

/// <summary>
/// The images of the messages (MarkdownMediaLoader.swift): a file of this PC, one of the host through the
/// daemon, or an address. Each is asked once however many views want it, and kept: 96 MB in memory, 256 MB on
/// the disk for those that carry a version. Any thread.
/// </summary>
internal sealed class MediaStore(ITimelineSource source, ICoreClient core, string folder, HttpClient? web = null)
{
    /// <summary>A bigger file shows how much of it has come.</summary>
    public const long Big = 1_500_000;
    private const long MemoryLimit = 96L << 20, DiskLimit = 256L << 20;
    private const int MetaForMs = 5 * 60_000;
    private static readonly TimeSpan MetaTimeout = TimeSpan.FromSeconds(20), FileTimeout = TimeSpan.FromSeconds(180);

    private readonly HttpClient web = web ?? new HttpClient { Timeout = FileTimeout };
    private readonly Dictionary<string, Task<MediaFile>> running = [];
    private readonly Dictionary<string, MediaMeta> metas = [];
    private readonly Dictionary<string, LinkedListNode<(string Key, MediaFile File)>> kept = [];
    private readonly LinkedList<(string Key, MediaFile File)> recent = [];
    private long held;

    /// <summary>The picture when it is in memory already: a row that comes back draws it at once.</summary>
    public MediaFile? Known(string target, string? threadId, uint? width = null)
    {
        lock (kept)
        {
            if (!kept.TryGetValue(Key(target, threadId, width), out var node)) return null;
            recent.Remove(node);
            recent.AddFirst(node);
            return node.Value.File;
        }
    }

    /// <param name="target">What the message names: a path, an address.</param>
    /// <param name="threadId">The thread its relative paths belong to.</param>
    /// <param name="width">In pixels; null: the whole picture.</param>
    /// <param name="progress">The part that came, 0 to 1, for a big file.</param>
    public Task<MediaFile> LoadAsync(string target, string? threadId, uint? width = null, Action<double>? progress = null)
    {
        if (Known(target, threadId, width) is { } known) return Task.FromResult(known);
        var key = Key(target, threadId, width);
        lock (running)
        {
            if (running.TryGetValue(key, out var now)) return now;
            return running[key] = Task.Run(async () =>
            {
                try
                {
                    var file = await ReadAsync(target, threadId, width, progress).ConfigureAwait(false);
                    if (file.Data is not null) Keep(key, file);
                    return file;
                }
                finally { lock (running) running.Remove(key); }
            });
        }
    }

    /// <summary>Retry: what was known of the file is asked again.</summary>
    public void Forget(string target, string? threadId)
    {
        lock (metas) metas.Remove($"{threadId} {target}");
    }

    /// <summary>The size of a file of the host, before its pixels; null when it is not one or cannot be known.</summary>
    public async Task<MediaMeta?> MetaAsync(string target, string? threadId)
    {
        if (Rust.MarkdownMediaSource(target) is not { source: MarkdownMediaSource.Host host } c || Here(c) is not null) return null;
        return (await HostMetaAsync(target, host.path, threadId).ConfigureAwait(false)).Meta;
    }

    /// <summary>Opens a file of the host with its program there.</summary>
    public async Task<bool> OpenOnHostAsync(string path, string? threadId) =>
        (await core.PostAsync("/api/media/open", new { path, thread = threadId }).ConfigureAwait(false)).Ok;

    private static string Key(string target, string? threadId, uint? width) => $"{threadId} {width} {target}";

    /// <summary>The file of this PC the target names, when it exists.</summary>
    private static string? Here(MarkdownMediaCandidate c)
    {
        if (c.localPath is not { Length: > 0 } path) return null;
        if (path.StartsWith('~')) path = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) + path[1..];
        return File.Exists(path) ? path : null;
    }

    private async Task<MediaFile> ReadAsync(string target, string? threadId, uint? width, Action<double>? progress)
    {
        if (Rust.MarkdownMediaSource(target) is not { } c) return Failed("", new MarkdownMediaFailure.Undecodable());
        if (Here(c) is { } local)
        {
            try { return new MediaFile(c.fileName, await File.ReadAllBytesAsync(local).ConfigureAwait(false)) { LocalPath = local }; }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return Failed(c.fileName, new MarkdownMediaFailure.LocalFile()); }
        }
        return c.source switch
        {
            MarkdownMediaSource.Web w => await WebAsync(c.fileName, w.url).ConfigureAwait(false),
            MarkdownMediaSource.Host h => await HostAsync(target, c.fileName, h.path, threadId, width, progress).ConfigureAwait(false),
            _ => Failed(c.fileName, new MarkdownMediaFailure.LocalFile()),
        };
    }

    private async Task<MediaFile> WebAsync(string name, string url)
    {
        try
        {
            if (url.StartsWith("data:", StringComparison.OrdinalIgnoreCase))
            {
                var comma = url.IndexOf(',');
                var data = comma < 0 ? "" : url[(comma + 1)..];
                return new MediaFile(name, url[..Math.Max(0, comma)].EndsWith(";base64", StringComparison.OrdinalIgnoreCase)
                    ? Convert.FromBase64String(Uri.UnescapeDataString(data)) : Encoding.UTF8.GetBytes(Uri.UnescapeDataString(data)));
            }
            using var answer = await web.GetAsync(new Uri(url)).ConfigureAwait(false);
            if (!answer.IsSuccessStatusCode) return Failed(name, new MarkdownMediaFailure.Status((ushort)answer.StatusCode, ""));
            return new MediaFile(name, await answer.Content.ReadAsByteArrayAsync().ConfigureAwait(false));
        }
        catch (TaskCanceledException) { return Failed(name, new MarkdownMediaFailure.TimedOut()); }
        catch (Exception e) when (e is HttpRequestException or IOException) { return Failed(name, new MarkdownMediaFailure.Offline()); }
        catch (Exception e) when (e is FormatException or UriFormatException or NotSupportedException) { return Failed(name, new MarkdownMediaFailure.Undecodable()); }
    }

    private async Task<MediaFile> HostAsync(string target, string name, string path, string? threadId, uint? width, Action<double>? progress)
    {
        if (core.BaseUrl is null) return Failed(name, new MarkdownMediaFailure.NoHost()) with { HostPath = path };
        var (meta, error) = await HostMetaAsync(target, path, threadId).ConfigureAwait(false);
        if (meta is null) return Failed(name, error!) with { HostPath = path };
        var ask = Rust.MarkdownMediaImageRequest(path, threadId, width is { } w ? Rust.MarkdownMediaWidth(w) : null, meta.Version.Length > 0 ? meta.Version : null);
        var file = new MediaFile(meta.Name.Length > 0 ? meta.Name : name, null) { Width = meta.Width, Height = meta.Height, HostPath = path };
        var saved = meta.Version.Length > 0 ? Path.Combine(folder, Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(core.BaseUrl + ask.pathAndQuery)))) : null;
        if (saved is not null && FromDisk(saved) is { } before) return file with { Data = before };
        using var stop = new CancellationTokenSource(FileTimeout);
        Action<ulong, ulong?>? tell = progress is null || meta.Bytes < Big ? null : (done, all) => progress(Math.Min(1, done / (double)(all ?? (ulong)meta.Bytes)));
        var (status, body, _) = await source.BytesAsync(ask.pathAndQuery, tell, stop.Token).ConfigureAwait(false);
        if (status is not (>= 200 and < 300))
        {
            return file with { Error = Rust.MarkdownMediaError(status == 0 ? stop.IsCancellationRequested ? new MarkdownMediaFailure.TimedOut() : new MarkdownMediaFailure.Offline() : new MarkdownMediaFailure.Status((ushort)status, Encoding.UTF8.GetString(body))) };
        }
        if (saved is not null) ToDisk(saved, body);
        return file with { Data = body };
    }

    private async Task<(MediaMeta? Meta, MarkdownMediaFailure? Error)> HostMetaAsync(string target, string path, string? threadId)
    {
        var key = $"{threadId} {target}";
        lock (metas) if (metas.TryGetValue(key, out var known) && Environment.TickCount64 - known.ReadAt < MetaForMs) return (known, null);
        using var stop = new CancellationTokenSource(MetaTimeout);
        var answer = await core.GetAsync(Rust.MarkdownMediaMetaRequest(path, threadId).pathAndQuery, stop.Token).ConfigureAwait(false);
        if (answer.Json is not { ValueKind: JsonValueKind.Object } json)
        {
            return (null, answer.Status == 0 ? stop.IsCancellationRequested ? new MarkdownMediaFailure.TimedOut() : new MarkdownMediaFailure.Offline() : new MarkdownMediaFailure.Status((ushort)answer.Status, answer.Body));
        }
        long Number(string field) => json.TryGetProperty(field, out var v) && v.ValueKind == JsonValueKind.Number ? (long)v.GetDouble() : 0;
        string Text(string field) => json.TryGetProperty(field, out var v) ? v.ValueKind == JsonValueKind.String ? v.GetString()! : v.ToString() : "";
        var meta = new MediaMeta(Text("name"), (int)Number("width"), (int)Number("height"), Number("bytes"), Text("version"), Environment.TickCount64);
        lock (metas) metas[key] = meta;
        return (meta, null);
    }

    private static MediaFile Failed(string name, MarkdownMediaFailure why) => new(name, null) { Error = Rust.MarkdownMediaError(why) };

    private void Keep(string key, MediaFile file)
    {
        lock (kept)
        {
            if (kept.Remove(key, out var old)) { recent.Remove(old); held -= old.Value.File.Data!.Length; }
            kept[key] = recent.AddFirst((key, file));
            held += file.Data!.Length;
            while (held > MemoryLimit && recent.Count > 1)
            {
                var last = recent.Last!;
                recent.RemoveLast();
                kept.Remove(last.Value.Key);
                held -= last.Value.File.Data!.Length;
            }
        }
    }

    private static byte[]? FromDisk(string path)
    {
        try
        {
            if (!File.Exists(path)) return null;
            var data = File.ReadAllBytes(path);
            File.SetLastWriteTimeUtc(path, DateTime.UtcNow);
            return data;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
    }

    /// <summary>The files used last stay, up to the limit.</summary>
    private void ToDisk(string path, byte[] data)
    {
        try
        {
            Directory.CreateDirectory(folder);
            File.WriteAllBytes(path + ".tmp", data);
            File.Move(path + ".tmp", path, true);
            var files = new DirectoryInfo(folder).GetFiles().OrderByDescending(f => f.LastWriteTimeUtc).ToList();
            var total = 0L;
            foreach (var f in files) if ((total += f.Length) > DiskLimit) f.Delete();
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }
}
