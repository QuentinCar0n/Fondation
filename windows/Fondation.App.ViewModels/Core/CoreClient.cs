using uniffi.fondation_client_core;

namespace Fondation.App.Core;

/// <summary><see cref="ICoreClient"/> on fondation-client-core, through its generated bindings.</summary>
public sealed partial class CoreClient : ICoreClient, ITimelineSource
{
    private readonly FondationClient client;

    /// <summary>Reads the disk (cache, secure store): call it off the UI thread.</summary>
    public CoreClient(string dataDirectory, string secretsDirectory, Action<string> log)
    {
        Directory.CreateDirectory(dataDirectory);
        client = new FondationClient(
            dataDirectory, new DpapiSecureStore(secretsDirectory), new Observer(this), new Log(log));
    }

    public event Action<CoreEvent>? Event;

    /// <summary>A view may still ask for something while the window goes away: it gets "nothing", not an exception.</summary>
    private volatile bool gone;

    public CoreConnection Connection => gone ? CoreConnection.Offline : Map(client.ConnectionState());

    public ShellInfo? Shell => !gone && client.Shell() is { } s
        ? new ShellInfo(
            s.environmentName,
            s.projects.ConvertAll(p => new ProjectInfo(p.id, p.name, p.rootPath) { Full = p }),
            s.activeThreads.ConvertAll(t => new ThreadInfo(t.id, t.projectId, t.title, t.status, t.updatedAtMs) { Full = t }),
            s.settledCount)
        {
            Machine = s.environment is { } e ? new MachineInfo(e.environmentId, e.name, e.daemonVersion, (ushort)e.protocolVersion, (ushort)e.minProtocolVersion) { Memory = e.idleRssKb > 0 ? Rust.IdleMemoryText(e.idleRssKb) : "", Capabilities = e.capabilities } : null,
        }
        : null;

    public Uri? BaseUrl { get; private set; }

    public Task<CoreAnswer> RequestAsync(string method, string path, string? json = null, CancellationToken stop = default) => AskAsync(method, path, json, null, stop);

    public Task<CoreAnswer> RequestAsync(string method, string path, string? json, TimeSpan limit, CancellationToken stop = default) =>
        AskAsync(method, path, json, (ulong)limit.TotalMilliseconds, stop);

    private async Task<CoreAnswer> AskAsync(string method, string path, string? json, ulong? limit, CancellationToken stop)
    {
        var (route, query) = Parts(path);
        try
        {
            var verb = Enum.Parse<RequestMethod>(method, true);
            var answer = await client.Request(verb, route, query, json, new RequestOptions(timeoutMs: limit, anyStatus: true)).WaitAsync(stop).ConfigureAwait(false);
            return new CoreAnswer(answer.status, answer.bodyJson ?? answer.bodyText ?? "") { Headers = answer.headers.DistinctBy(h => h.name).ToDictionary(h => h.name, h => h.value) };
        }
        catch (ClientException.Unauthorized) { return new CoreAnswer(401, ""); }
        catch (Exception e) when (e is ClientException or ObjectDisposedException or OperationCanceledException) { return CoreAnswer.None; }
    }

    /// <summary>The core takes the query apart from the path.</summary>
    private static (string Route, List<QueryItem> Query) Parts(string path)
    {
        var cut = path.IndexOf('?');
        return cut < 0 ? (path, []) : (path[..cut], [.. path[(cut + 1)..].Split('&').Select(p => p.Split('=', 2))
            .Select(p => new QueryItem(Uri.UnescapeDataString(p[0]), p.Length > 1 ? Uri.UnescapeDataString(p[1]) : ""))]);
    }

    public async Task RefreshAsync()
    {
        try { await client.RefreshShell().ConfigureAwait(false); }
        catch (Exception e) when (e is ClientException or ObjectDisposedException) { }
    }

    public async Task ConnectLocalAsync(Uri baseUrl, string? apiToken)
    {
        BaseUrl = new Uri(baseUrl.GetLeftPart(UriPartial.Authority));
        try
        {
            await client.Attach(baseUrl.GetLeftPart(UriPartial.Authority), apiToken).ConfigureAwait(false);
        }
        finally
        {
            // After a failed first load too: the client is attached, and Start retries.
            client.Start();
        }
    }

    public void Disconnect()
    {
        if (!gone) client.Stop();
    }

    public Task OpenThreadAsync(string threadId) => gone ? Task.CompletedTask : client.OpenThread(threadId);

    public void MarkVisited(string threadId)
    {
        if (!gone) client.MarkThreadVisited(threadId);
    }

    public void MarkUnread(string threadId)
    {
        if (!gone) client.MarkThreadUnread(threadId);
    }

    public async Task<CoreAnswer> UploadAsync(string path, string file, string mime, Action<double> progress, CancellationToken stop = default)
    {
        var cut = path.IndexOf('?');
        List<QueryItem> query = cut < 0 ? [] : [.. path[(cut + 1)..].Split('&').Select(p => p.Split('=', 2)).Select(p => new QueryItem(p[0], Uri.UnescapeDataString(p[1])))];
        using var transfer = new Transfer(new Progress(progress));
        await using var cancel = stop.Register(transfer.Cancel);
        try
        {
            var answer = await client.RequestBytes(RequestMethod.Post, cut < 0 ? path : path[..cut], query, new RequestBody.File(mime, file), new BytesOptions(anyStatus: true), transfer).ConfigureAwait(false);
            return new CoreAnswer(answer.status, answer.data is { } data ? System.Text.Encoding.UTF8.GetString(data) : "");
        }
        catch (Exception e) when (e is ClientException or ObjectDisposedException) { return CoreAnswer.None; }
    }

    public async Task<BytesAnswer> BytesAsync(string path, string known, TimeSpan limit)
    {
        try
        {
            List<HttpHeader>? headers = known.Length == 0 ? null : [new HttpHeader("If-None-Match", known)];
            var (route, query) = Parts(path);
            var answer = await client.RequestBytes(RequestMethod.Get, route, query, null, new BytesOptions(idleTimeoutMs: (ulong)limit.TotalMilliseconds, headers: headers, anyStatus: true), null).ConfigureAwait(false);
            return new(answer.status, answer.data, answer.headers.Find(h => h.name.Equals("etag", StringComparison.OrdinalIgnoreCase))?.value ?? "");
        }
        catch (Exception e) when (e is ClientException or ObjectDisposedException) { return new(0, null, ""); }
    }

    public async Task<string?> DownloadAsync(string path, string file, CancellationToken stop = default)
    {
        try
        {
            var folder = Path.GetDirectoryName(file)!;
            Directory.CreateDirectory(folder);
            using var transfer = new Transfer(null);
            await using var cancel = stop.Register(transfer.Cancel);
            // Always a file: a video does not go through the memory. It takes its name once it is whole.
            var answer = await client.RequestBytes(RequestMethod.Get, path, [], null, new BytesOptions(folder: folder, maxInMemory: 0), transfer).ConfigureAwait(false);
            if (answer.filePath is not { } made) return null;
            File.Move(made, file, true);
            return file;
        }
        catch (Exception e) when (e is ClientException or ObjectDisposedException or IOException or UnauthorizedAccessException) { return null; }
    }

    Task<TurnSendResult> ICoreClient.SendTurnAsync(OutgoingTurn turn, TargetThread? target) => client.SendTurn(turn, target);

    Task<NewThreadResult?> ICoreClient.CreateThreadAsync(NewThread thread) => client.CreateThreadWith(thread);

    FondationClient? ICoreClient.Native => gone ? null : client;

    private (string Machine, CoreMachineData Data)? data;

    /// <summary>One for each machine: what the core knows of a change that waits is in it.</summary>
    IMachineData ICoreClient.Data(DeviceState state)
    {
        var machine = BaseUrl?.GetLeftPart(UriPartial.Authority) ?? "";
        if (gone || machine.Length == 0) return PlainMachineData.Of(this);
        if (data is { } now && now.Machine == machine) return now.Data;
        var made = new CoreMachineData(client, state, machine);
        data = (machine, made);
        return made;
    }

    private sealed class Progress(Action<double> tell) : TransferObserver
    {
        public void OnProgress(TransferPhase phase, ulong done, ulong? total)
        {
            if (phase == TransferPhase.Sending && total is > 0 and var all) tell((double)done / all);
        }
    }

    public IReadOnlyList<TimelineEntry> Timeline(string threadId) =>
        gone ? [] : client.Timeline(threadId).ConvertAll(i => Map(i));

    public void Dispose()
    {
        if (gone) return;
        client.Stop();
        gone = true;
        data?.Data.Dispose();
        client.Dispose();
    }

    private static TimelineEntry Map(TimelineItemView i)
    {
        var entry = new TimelineEntry(i.id, i.ordinal, Map(i.kind), i.text, i.streaming) { UpdatedAtMs = i.updatedAtMs, RunId = i.runId, Details = i.details };
        return i.itemType.Length == 0 ? entry : entry with { Type = i.itemType };
    }

    private static TimelineRole Map(TimelineKind kind) => kind switch
    {
        TimelineKind.User => TimelineRole.User,
        TimelineKind.Assistant => TimelineRole.Assistant,
        TimelineKind.Tool => TimelineRole.Tool,
        TimelineKind.Approval => TimelineRole.Approval,
        TimelineKind.Question => TimelineRole.Question,
        _ => TimelineRole.Other,
    };

    private static CoreConnection Map(ConnectionState state) => state switch
    {
        ConnectionState.Online => CoreConnection.Online,
        ConnectionState.Connecting => CoreConnection.Connecting,
        ConnectionState.Revoked => CoreConnection.Revoked,
        ConnectionState.Incompatible => CoreConnection.Incompatible,
        ConnectionState.SignInRequired => CoreConnection.SignInRequired,
        ConnectionState.AccountRootChanged => CoreConnection.AccountRootChanged,
        _ => CoreConnection.Offline,
    };

    /// <summary>The core keeps its observer: it holds the client weakly, or neither is ever freed.</summary>
    private sealed class Observer(CoreClient owner) : ClientObserver
    {
        private readonly WeakReference<CoreClient> owner = new(owner);

        public void OnEvent(ClientEvent @event)
        {
            if (!owner.TryGetTarget(out var target)) return;
            CoreEvent? e = @event switch
            {
                ClientEvent.ConnectionStateChanged c => new CoreEvent.ConnectionChanged(Map(c.state)),
                ClientEvent.ShellChanged => new CoreEvent.ShellChanged(),
                ClientEvent.TimelineDelta d => new CoreEvent.TimelineChanged(d.threadId),
                ClientEvent.ApprovalRequested a => new CoreEvent.TimelineChanged(a.threadId),
                ClientEvent.NoticePosted n => new CoreEvent.Notice(n.message),
                ClientEvent.StreamEvent s => new CoreEvent.Stream(s.name, s.payloadJson),
                ClientEvent.StreamResynced => new CoreEvent.Stream("", ""),
                _ => null,
            };
            if (e is not null) target.Event?.Invoke(e);
        }
    }

    private sealed class Log(Action<string> write) : Logger
    {
        void Logger.Log(LogLevel level, string message)
        {
            if (level != LogLevel.Debug) write($"core {level}: {message}");
        }
    }
}
