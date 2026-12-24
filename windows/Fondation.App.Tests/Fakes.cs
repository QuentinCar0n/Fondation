using System.Net;
using System.Net.Sockets;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json.Nodes;
using Fondation.App.Core;
using Fondation.App.Daemon;
using Fondation.App.Shell;
using uniffi.fondation_client_core;
using TimelineEntry = Fondation.App.Core.TimelineEntry;

namespace Fondation.App.Tests;

internal static class Setup
{
    /// <summary>The timelines are read at once: a test sees them without waiting.</summary>
    [ModuleInitializer]
    internal static void Inline() => ThreadPageViewModel.Inline = true;
}

/// <summary>A folder that goes with the test.</summary>
internal sealed class TempFolder : IDisposable
{
    public string Path { get; } = Directory.CreateTempSubdirectory("fondation-app-é ").FullName;

    public string File(string name) => System.IO.Path.Combine(Path, name);

    public void Dispose()
    {
        try { Directory.Delete(Path, true); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }
}

/// <summary>What a running fondationd shows of itself: the lock, daemon.json, the identity, /api/health.</summary>
internal sealed class FakeDaemon : IDisposable
{
    private readonly FileStream held;
    private readonly TcpListener listener = new(IPAddress.Loopback, 0);
    private readonly string folder;

    public FakeDaemon(string folder, string answersAs = "env_1", bool listens = true, bool answers = true)
    {
        this.folder = folder;
        Directory.CreateDirectory(folder);
        File.WriteAllText(Path.Combine(folder, "identity.json"), """{"environment_id":"env_1"}""");
        File.WriteAllText(Path.Combine(folder, "api-token"), "token-of-the-folder\n");
        held = new FileStream(Path.Combine(folder, "daemon.lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.ReadWrite);
        held.Lock(0, long.MaxValue);
        listener.Start();
        if (answers) _ = Serve(answersAs);
        if (listens) WriteSidecar();
    }

    public int Port => ((IPEndPoint)listener.LocalEndpoint).Port;

    /// <summary>Every request head received: no token may ever be in a probe.</summary>
    public List<string> Requests { get; } = [];

    public void WriteSidecar() =>
        File.WriteAllText(Path.Combine(folder, "daemon.json"), $$"""{"pid":{{Environment.ProcessId}},"port":{{Port}}}""");

    public void Dispose()
    {
        listener.Stop();
        held.Dispose();
    }

    private async Task Serve(string id)
    {
        try
        {
            while (true)
            {
                using var c = await listener.AcceptTcpClientAsync();
                var buffer = new byte[4096];
                var n = await c.GetStream().ReadAsync(buffer);
                lock (Requests) Requests.Add(Encoding.ASCII.GetString(buffer, 0, n));
                var body = $$"""{"environment_id":"{{id}}"}""";
                await c.GetStream().WriteAsync(Encoding.ASCII.GetBytes(
                    $"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.Length}\r\nConnection: close\r\n\r\n{body}"));
            }
        }
        catch (Exception e) when (e is SocketException or ObjectDisposedException or IOException) { }
    }
}

internal sealed class FakeProcess : IDaemonProcess
{
    public bool HasExited { get; private set; }
    public int ExitCode { get; private set; }
    public bool Killed { get; private set; }
    public event Action? Exited;

    public void Exit(int code)
    {
        ExitCode = code;
        HasExited = true;
        Exited?.Invoke();
    }

    public void Kill()
    {
        Killed = true;
        Exit(-1);
    }
}

internal sealed class FakeHost : IDaemonHost
{
    public Dictionary<string, string> Variables { get; } = [];
    public LogonTask? Task { get; set; }
    public Func<bool> OnRunTask { get; set; } = () => false;
    public Func<string, int, FakeProcess?> OnStart { get; set; } = (_, _) => null;
    public int Starts;

    public LogonTask? FindTask() => Task;
    public bool RunTask() => OnRunTask();
    public string? Variable(string name) => Variables.GetValueOrDefault(name);

    public List<string> Services { get; } = [];
    public Func<string, int> OnService { get; set; } = _ => 0;

    public (int Code, string Output) Service(string program, params string[] arguments)
    {
        Services.Add(string.Join(' ', arguments));
        return (OnService(arguments[0]), "");
    }

    public IDaemonProcess? Start(string program, string dataDirectory, int port)
    {
        Interlocked.Increment(ref Starts);
        return OnStart(dataDirectory, port);
    }
}

internal sealed class FakeCore : ICoreClient, ITimelineSource
{
    public event Action<CoreEvent>? Event;
    public CoreConnection Connection { get; private set; }
    public ShellInfo? Shell { get; private set; }
    public Dictionary<string, List<TimelineEntry>> Timelines { get; } = [];
    public List<(Uri Url, string? Token)> Connects { get; } = [];
    public bool Fails { get; set; }

    public Task ConnectLocalAsync(Uri baseUrl, string? apiToken)
    {
        lock (Connects) Connects.Add((baseUrl, apiToken));
        if (Fails) throw new InvalidOperationException("refused");
        Go(CoreConnection.Online);
        return Task.CompletedTask;
    }

    public void Go(CoreConnection state)
    {
        Connection = state;
        Event?.Invoke(new CoreEvent.ConnectionChanged(state));
    }

    public void Give(ShellInfo shell)
    {
        Shell = shell;
        Event?.Invoke(new CoreEvent.ShellChanged());
    }

    public void Give(string thread, params TimelineEntry[] items)
    {
        Timelines[thread] = [.. items];
        Event?.Invoke(new CoreEvent.TimelineChanged(thread));
    }

    public List<string> Visited { get; } = [];
    public List<string> Unread { get; } = [];
    public void MarkVisited(string threadId) => Visited.Add(threadId);
    public void MarkUnread(string threadId) => Unread.Add(threadId);

    /// <summary>Files sent: the route, the file, its type.</summary>
    public List<(string Path, string File, string Mime)> Sent { get; } = [];

    public Task<CoreAnswer> UploadAsync(string path, string file, string mime, Action<double> progress, CancellationToken stop = default)
    {
        Sent.Add((path, file, mime));
        progress(0.5);
        return RequestAsync("POST", path.Split('?')[0], null, stop);
    }

    public Task<BytesAnswer> BytesAsync(string path, string known, TimeSpan limit) => Task.FromResult(new BytesAnswer(404, null, ""));

    public Task<string?> DownloadAsync(string path, string file, CancellationToken stop = default) => Task.FromResult<string?>(null);

    public List<uniffi.fondation_client_core.OutgoingTurn> Turns { get; } = [];
    public List<uniffi.fondation_client_core.NewThread> Made { get; } = [];
    public string? TurnFailure { get; set; }
    public string? MakeFailure { get; set; }

    /// <summary>The status of a failure: 0 when the daemon did not answer.</summary>
    public ushort FailureStatus { get; set; } = 409;

    /// <summary>A turn waits for this before its answer.</summary>
    public Task Gate { get; set; } = Task.CompletedTask;

    async Task<uniffi.fondation_client_core.TurnSendResult> ICoreClient.SendTurnAsync(uniffi.fondation_client_core.OutgoingTurn turn, uniffi.fondation_client_core.TargetThread? target)
    {
        Turns.Add(turn);
        var n = Turns.Count;
        await Gate;
        return new uniffi.fondation_client_core.TurnSendResult(TurnFailure is null ? (ushort)200 : FailureStatus, TurnFailure, null, turn.runId ?? $"run_{n}", turn.idempotencyKey ?? $"key_{n}");
    }

    Task<uniffi.fondation_client_core.NewThreadResult?> ICoreClient.CreateThreadAsync(uniffi.fondation_client_core.NewThread thread)
    {
        Made.Add(thread);
        return Task.FromResult<uniffi.fondation_client_core.NewThreadResult?>(new(thread.threadId ?? "thr_new" + Made.Count, thread.idempotencyKey ?? "k" + Made.Count, MakeFailure is null ? (ushort)200 : FailureStatus, MakeFailure));
    }

    /// <summary>Where the app said the user is, and the threads it said were read.</summary>
    internal FakePresence Presence { get; } = new();

    IPresence ICoreClient.MakePresence(uniffi.fondation_client_core.DeviceState state) => Presence;

    internal sealed class FakePresence : IPresence
    {
        public List<(bool Active, string? Thread, bool Heartbeat)> Reports { get; } = [];
        public List<string> Read { get; } = [];
        public int Refreshes { get; private set; }

        /// <summary>What the daemon answers next.</summary>
        public PresenceUpdate? Next { get; set; }

        public Task<PresenceUpdate?> ReportAsync(bool active, string? thread, bool heartbeat, long nowMs) { Reports.Add((active, thread, heartbeat)); return Task.FromResult(Next); }
        public Task<PresenceUpdate?> RefreshAsync(long nowMs) { Refreshes++; return Task.FromResult(Next); }
        public Task TellReadAsync(string thread) { Read.Add(thread); return Task.CompletedTask; }
    }

    public Uri? BaseUrl { get; set; } = new("http://127.0.0.1:7480");

    /// <summary>The routes this daemon answers, by "GET /api/x"; the others give 404.</summary>
    public Dictionary<string, Func<string?, CoreAnswer>> Routes { get; } = [];

    /// <summary>Every request, "PUT /api/x {json}".</summary>
    public List<string> Requests { get; } = [];

    public Task<CoreAnswer> RequestAsync(string method, string path, string? json = null, CancellationToken stop = default)
    {
        lock (Requests) Requests.Add($"{method} {path}{(json is null ? "" : " " + json)}");
        return Task.FromResult(Routes.TryGetValue($"{method} {path}", out var answer) ? answer(json) : new CoreAnswer(404, ""));
    }

    public Task RefreshAsync()
    {
        lock (Requests) Requests.Add("refresh");
        return Task.CompletedTask;
    }

    public void Disconnect() => Go(CoreConnection.Offline);

    public Task OpenThreadAsync(string threadId) =>
        Fails ? Task.FromException(new InvalidOperationException("refused")) : Task.CompletedTask;

    public IReadOnlyList<TimelineEntry> Timeline(string threadId) => Timelines.GetValueOrDefault(threadId) ?? [];

    /// <summary>The page of a thread as the daemon writes it, where a test needs more than <see cref="Timelines"/>.</summary>
    public Dictionary<string, JsonObject> Pages { get; } = [];
    public List<string> Asked { get; } = [];
    public Dictionary<string, (int, byte[], string)> Files { get; } = [];

    private readonly ConditionalWeakTable<TimelineModel, string> fed = [];

    public TimelineFeed Feed(string threadId, TimelineModel model)
    {
        var page = Pages.GetValueOrDefault(threadId);
        if (page is null && !Timelines.ContainsKey(threadId)) return new(false, false);
        page ??= Page(threadId, [.. Timeline(threadId).OrderBy(i => i.Ordinal).Select(i => Item(threadId, i.Id, i.Ordinal, new JsonObject { ["type"] = i.Type, ["text"] = i.Text, ["streaming"] = i.Streaming }))]);
        // As the core does: what did not change is not read again.
        var text = page.ToJsonString();
        if (fed.TryGetValue(model, out var before) && before == text) return new(true, false);
        fed.AddOrUpdate(model, text);
        model.Load(text, new TimelineLoad.Recent(), false);
        return new(true, false);
    }

    public static JsonObject Page(string thread, JsonNode[] items, string state = "idle", string? run = null) => new()
    {
        ["thread"] = new JsonObject { ["id"] = thread, ["title"] = "T", ["project_id"] = "p1", ["run_state"] = new JsonObject { ["kind"] = state, ["run_id"] = run } },
        ["items"] = new JsonArray(items), ["has_earlier"] = false, ["total_items"] = items.Length,
    };

    public static JsonObject Item(string thread, string id, ulong ordinal, JsonObject kind, string run = "r1") => new()
    {
        ["id"] = id, ["thread_id"] = thread, ["run_id"] = run, ["ordinal"] = ordinal, ["created_at_ms"] = 1_000 * (long)ordinal, ["updated_at_ms"] = 1_000 * (long)ordinal, ["kind"] = kind,
    };

    public ItemDetails? Details(string threadId, string itemId) => null;
    public ThreadView? Thread(string threadId) => Shell?.Threads.FirstOrDefault(t => t.Id == threadId)?.Full;
    public Task LoadEarlierAsync(string threadId) => Ask($"earlier {threadId}");
    public Task LoadAroundAsync(string threadId, ulong ordinal) => Ask($"around {threadId} {ordinal}");
    public Task LoadGapAsync(string threadId, string itemId) => Ask($"gap {threadId} {itemId}");
    public Task<(int Status, byte[] Body, string Mime)> BytesAsync(string path, Action<ulong, ulong?>? progress = null, CancellationToken stop = default) =>
        Task.FromResult(Files.TryGetValue(path, out var f) ? f : (404, [], ""));
    public void Listen(params string[] names) => Asked.AddRange(names);
    public void Say(string name, string json) => Event?.Invoke(new CoreEvent.Stream(name, json));

    private Task Ask(string what)
    {
        Asked.Add(what);
        return Task.CompletedTask;
    }

    public void Dispose() { }
}
