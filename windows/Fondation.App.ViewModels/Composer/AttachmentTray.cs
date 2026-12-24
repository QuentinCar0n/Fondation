using System.Text.Json;
using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Composer;

/// <summary>A file on its way to the daemon.</summary>
public sealed class Upload(string path, string mime)
{
    public string Path { get; } = path;
    public string Name => System.IO.Path.GetFileName(Path);
    public string Mime { get; } = mime;
    public long Size { get; } = SizeOf(path);

    /// <summary>The part sent, 0 to 1.</summary>
    public double Progress { get; internal set; }
    public bool Failed { get; internal set; }
    internal CancellationTokenSource Stop { get; } = new();

    private static long SizeOf(string path)
    {
        try { return new FileInfo(path).Length; }
        catch (IOException) { return 0; }
    }
}

/// <summary>
/// The files of the message being written: those that are sent to the daemon as they are picked, then those it has
/// (AttachmentUploads, MacAttachmentTray.swift). The limits and their words are the core's (<c>logic/files/intake</c>).
/// Lives on the UI thread.
/// </summary>
public sealed class AttachmentTray(ICoreClient core, Action<Action> post, string pasteFolder)
{
    public static readonly TimeSpan NoticeFor = TimeSpan.FromSeconds(6);
    private readonly List<Upload> uploads = [];
    private List<TurnAttachment> ready = [];

    /// <summary>Where each file came from, by its hash: its picture and its preview need no download.</summary>
    private readonly Dictionary<string, string> origins = [];
    private int noticeRound;

    public event Action? Changed;

    /// <summary>The bytes sent of one upload changed.</summary>
    public event Action<Upload>? Progressed;

    public IReadOnlyList<Upload> Uploads => uploads;
    internal IReadOnlyList<TurnAttachment> Ready => ready;
    public int Count => ready.Count;
    public bool IsEmpty => ready.Count == 0 && uploads.Count == 0;

    /// <summary>What was refused and why, one line each; "": nothing.</summary>
    public string Notice { get; private set; } = "";

    /// <summary>The file on this PC an attachment was made from, or null.</summary>
    internal string? OriginOf(TurnAttachment a) => origins.GetValueOrDefault(a.hashBlake3) is { } path && File.Exists(path) ? path : null;

    /// <summary>Sends each file; those over the limits are named in <see cref="Notice"/>.</summary>
    public async Task AddAsync(IReadOnlyList<string> paths)
    {
        List<IncomingFile> asked = [];
        foreach (var p in paths) asked.Add(new(Path.GetFileName(p), Rust.MimeForFileName(Path.GetFileName(p)), (ulong)new Upload(p, "").Size));
        var limits = Rust.CheckAttachments(asked, (uint)(ready.Count + uploads.Count), (ulong)ready.Where(a => Rust.AttachmentLook(a.filename, a.mime).kind == AttachmentKind.Image).Sum(a => (long)a.sizeBytes));
        if (limits.message is { Length: > 0 } words) Say(words);
        var taken = limits.accepted.Select(i => new Upload(paths[(int)i], asked[(int)i].mime)).ToList();
        uploads.AddRange(taken);
        Changed?.Invoke();
        foreach (var u in taken) await SendAsync(u);
    }

    /// <summary>An image or a long text from the clipboard: a file of its own, so that it can be tried again and opened.</summary>
    public string PastePath(string name)
    {
        var folder = Path.Combine(pasteFolder, Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(folder);
        return Path.Combine(folder, name);
    }

    public Task RetryAsync(Upload upload)
    {
        if (!uploads.Contains(upload) || !upload.Failed) return Task.CompletedTask;
        upload.Failed = false;
        upload.Progress = 0;
        Changed?.Invoke();
        return SendAsync(upload);
    }

    public void Remove(Upload upload)
    {
        upload.Stop.Cancel();
        if (uploads.Remove(upload)) Changed?.Invoke();
    }

    internal void Remove(TurnAttachment attachment)
    {
        if (ready.Remove(attachment)) Changed?.Invoke();
    }

    public void DismissNotice()
    {
        Notice = "";
        Changed?.Invoke();
    }

    /// <summary>The files of a draft, a queued message or a message that came back, in place of those here.</summary>
    internal void Set(IReadOnlyList<TurnAttachment> next)
    {
        ready = [.. next];
        Changed?.Invoke();
    }

    /// <summary>A message that was refused gives its files back, before those added since.</summary>
    internal void GiveBack(IReadOnlyList<TurnAttachment> back) => Set([.. back, .. ready.Where(a => !back.Contains(a))]);

    private async Task SendAsync(Upload u)
    {
        var answer = await core.UploadAsync($"/api/assets?filename={Uri.EscapeDataString(u.Name)}&mime={Uri.EscapeDataString(u.Mime)}", u.Path, u.Mime, part => post(() =>
        {
            if (u.Failed || part <= u.Progress) return;
            u.Progress = Math.Min(1, part);
            Progressed?.Invoke(u);
        }), u.Stop.Token);
        // Removed while it was sent: it does not join the message.
        if (!uploads.Contains(u)) return;
        if (Read(answer) is { } done)
        {
            uploads.Remove(u);
            origins[done.hashBlake3] = u.Path;
            ready.Add(done);
        }
        else
        {
            u.Failed = true;
            Say(Texts.Attach_Failed.Fill(("name", u.Name)));
        }
        Changed?.Invoke();
    }

    private static TurnAttachment? Read(CoreAnswer answer) => answer.Json is { } json ? Read(json) : null;

    internal static TurnAttachment? Read(JsonElement o)
    {
        if (o.ValueKind != JsonValueKind.Object || !o.TryGetProperty("hash_blake3", out var hash)) return null;
        string Text(string name) => o.TryGetProperty(name, out var v) ? v.GetString() ?? "" : "";
        return new(hash.GetString() ?? "", Text("filename"), Text("mime"), o.TryGetProperty("size_bytes", out var size) ? size.GetUInt64() : 0);
    }

    private void Say(string words)
    {
        Notice = words;
        var mine = ++noticeRound;
        _ = Task.Delay(NoticeFor).ContinueWith(_ => post(() => { if (mine == noticeRound) DismissNotice(); }), TaskScheduler.Default);
    }
}
