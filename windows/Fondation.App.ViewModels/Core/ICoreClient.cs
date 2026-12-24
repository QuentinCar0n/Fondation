using uniffi.fondation_client_core;

namespace Fondation.App.Core;

/// <summary>Where the client stands with its daemon (the core's ConnectionState).</summary>
public enum CoreConnection { Offline, Connecting, Online, Revoked, Incompatible, SignInRequired, AccountRootChanged }

public sealed record ProjectInfo(string Id, string Name, string RootPath)
{
    /// <summary>All that the core knows of the project: its usual provider, branch, script.</summary>
    internal ProjectView Full { get => field ?? new ProjectView(Id, Name, RootPath); init; }

    /// <summary>The built-in project of the threads without a project.</summary>
    public const string NoProjectId = "prj_no_project";

    /// <summary>The hidden project of a bot: never shown as a project.</summary>
    public static bool IsBotProject(string? id) => id?.StartsWith("prj_bot_", StringComparison.Ordinal) == true;
}

public sealed record ThreadInfo(string Id, string? ProjectId, string Title, string Status, long UpdatedAtMs)
{
    /// <summary>All that the core knows of the thread: pin, snooze, branch, run, waiting requests...</summary>
    internal ThreadView Full { get => field ?? new ThreadView(Id, ProjectId, Title, Status, UpdatedAtMs); init; }
}

/// <summary>Who answers, and which protocol it speaks.</summary>
public sealed record MachineInfo(string Id, string Name, string Version, ushort Protocol, ushort MinProtocol)
{
    /// <summary>What the daemon uses at rest: "24.1 MB", or "".</summary>
    public string Memory { get; init; } = "";

    /// <summary>What it can do, by the names it announces: "simulators".</summary>
    public IReadOnlyList<string> Capabilities { get; init; } = [];
}

public sealed record ShellInfo(
    string EnvironmentName, IReadOnlyList<ProjectInfo> Projects, IReadOnlyList<ThreadInfo> Threads, ulong SettledCount)
{
    /// <summary>Null from a daemon that has not answered yet.</summary>
    public MachineInfo? Machine { get; init; }
}

public enum TimelineRole { User, Assistant, Tool, Approval, Question, Other }

public sealed record TimelineEntry(string Id, ulong Ordinal, TimelineRole Role, string Text, bool Streaming)
{
    /// <summary>The type of the item on the wire: the timeline rows are registered under it.</summary>
    public string Type { get; init; } = Role switch
    {
        TimelineRole.User => "user_message",
        TimelineRole.Assistant => "assistant_message",
        TimelineRole.Tool => "tool",
        TimelineRole.Approval => "approval_request",
        TimelineRole.Question => "user_input_request",
        _ => "other",
    };

    public long UpdatedAtMs { get; init; }

    /// <summary>The run it belongs to, or "".</summary>
    public string RunId { get; init; } = "";

    /// <summary>The fields of its type, typed by the core; null for a type without any.</summary>
    internal ItemDetails? Details { get; init; }

    /// <summary>What the core made of the item to draw it; null outside a timeline.</summary>
    internal TimelineCard? Card { get; init; }

    public long CreatedAtMs { get; init; }
}

public abstract record CoreEvent
{
    public sealed record ConnectionChanged(CoreConnection State) : CoreEvent;
    public sealed record ShellChanged : CoreEvent;
    public sealed record TimelineChanged(string ThreadId) : CoreEvent;
    public sealed record Notice(string Message) : CoreEvent;

    /// <summary>An event of the daemon the app asked for, with its JSON. No name: some were missed, read again what they change.</summary>
    public sealed record Stream(string Name, string Json) : CoreEvent;
}

/// <summary>The other devices of the user (NoticePresence of the core). No answer changes nothing.</summary>
internal interface IPresence
{
    /// <summary>On each change, and every 30 seconds with <paramref name="heartbeat"/>.</summary>
    Task<PresenceUpdate?> ReportAsync(bool active, string? thread, bool heartbeat, long nowMs);

    /// <summary>Before a notice is submitted; nothing when it was read a moment ago.</summary>
    Task<PresenceUpdate?> RefreshAsync(long nowMs);

    /// <summary>The thread was read here: its notices leave the other devices.</summary>
    Task TellReadAsync(string thread);
}

/// <summary>
/// The core as the app sees it. The generated bindings stay behind <see cref="CoreClient"/>: a page
/// that needs one more call adds it here, and the tests have a fake.
/// </summary>
public interface ICoreClient : IDisposable
{
    /// <summary>Raised on a thread of the core, never on the UI thread.</summary>
    event Action<CoreEvent>? Event;

    CoreConnection Connection { get; }

    /// <summary>The last shell known, from the cache before any connection.</summary>
    ShellInfo? Shell { get; }

    /// <summary>
    /// Points the client at a daemon with the API token of this PC, then follows it live. Throws
    /// when the first load fails; the client stays attached and retries by itself.
    /// </summary>
    Task ConnectLocalAsync(Uri baseUrl, string? apiToken);

    /// <summary>Reads the shell again now.</summary>
    Task RefreshAsync();

    /// <summary>Stops following the daemon; the client stays usable from its cache.</summary>
    void Disconnect();

    Task OpenThreadAsync(string threadId);

    /// <summary>The thread is on screen: its mark "unread" goes.</summary>
    void MarkVisited(string threadId);

    void MarkUnread(string threadId);

    /// <summary>The daemon the client is attached to, or null.</summary>
    Uri? BaseUrl { get; }

    /// <summary>
    /// Any route of the daemon, with the credential of the connection. Never throws: no answer is status 0.
    /// The routes several areas use are in <see cref="CoreCalls"/>.
    /// </summary>
    Task<CoreAnswer> RequestAsync(string method, string path, string? json = null, CancellationToken stop = default);

    /// <summary>The same with a limit of its own: without one the core gives up after 15 seconds.</summary>
    Task<CoreAnswer> RequestAsync(string method, string path, string? json, TimeSpan limit, CancellationToken stop = default) => RequestAsync(method, path, json, stop);

    IReadOnlyList<TimelineEntry> Timeline(string threadId);

    /// <summary>
    /// Sends a file of this PC as the body of a POST; <paramref name="progress"/> gets the part sent, 0 to 1, on
    /// any thread. Never throws: no answer is status 0.
    /// </summary>
    Task<CoreAnswer> UploadAsync(string path, string file, string mime, Action<double> progress, CancellationToken stop = default);

    /// <summary>Sends a message as the composer does: started, steered or queued. Tried again on a lost answer.</summary>
    /// <summary>A small file of the daemon, and its mark; with the <paramref name="known"/> mark it answers 304 when nothing changed.</summary>
    Task<BytesAnswer> BytesAsync(string path, string known, TimeSpan limit);

    /// <summary>What the daemon answers to a GET, written in <paramref name="file"/> with its folder; null: it did not come.</summary>
    Task<string?> DownloadAsync(string path, string file, CancellationToken stop = default);

    /// <summary>Where the user is, told to the daemon and read from it, for the notices. One for the app.</summary>
    internal IPresence MakePresence(DeviceState state);

    internal Task<TurnSendResult> SendTurnAsync(OutgoingTurn turn, TargetThread? target);

    /// <summary>The client itself, for the models of the core that work on it (diagnostics, the GitHub App); null in a test.</summary>
    internal FondationClient? Native => null;

    /// <summary>The values and the settings the attached machine keeps, with the copy that <paramref name="state"/> holds.</summary>
    internal IMachineData Data(DeviceState state) => PlainMachineData.Of(this);

    /// <summary>Makes a thread; null: the app is closing.</summary>
    internal Task<NewThreadResult?> CreateThreadAsync(NewThread thread);
}
