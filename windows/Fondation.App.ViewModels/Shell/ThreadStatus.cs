namespace Fondation.App.Shell;

/// <summary>Status of a thread row, with the shared words of the Apple apps (FStatus.swift).</summary>
public enum ThreadStatus { Age, NeedsYou, Working, Failed, Done }

public static class ThreadStatuses
{
    /// <summary>A finished thread says Done this long, then its age.</summary>
    private const long DoneForMs = 120_000;

    public static ThreadStatus Of(string status, long updatedAtMs, long nowMs) => status switch
    {
        "awaiting_input" => ThreadStatus.NeedsYou,
        _ when IsWorking(status) => ThreadStatus.Working,
        "failed" => ThreadStatus.Failed,
        "completed" when nowMs - updatedAtMs < DoneForMs => ThreadStatus.Done,
        _ => ThreadStatus.Age,
    };

    /// <summary>A thread that waits for an approval needs the user, whatever its run does.</summary>
    internal static ThreadStatus Of(uniffi.fondation_client_core.ThreadView t, long nowMs) =>
        t.pendingApprovals > 0 ? ThreadStatus.NeedsYou : Of(t.status, t.updatedAtMs, nowMs);

    public static bool IsWorking(string status) => status is "starting" or "running" or "compacting" or "awaiting_checkpoint";

    public static string Word(ThreadStatus status) => status switch
    {
        ThreadStatus.NeedsYou => "Needs you",
        ThreadStatus.Working => "Working",
        ThreadStatus.Failed => "Failed",
        ThreadStatus.Done => "Done",
        _ => "",
    };

    /// <summary>"now", "5m", "3h", "2d".</summary>
    public static string Age(long updatedAtMs, long nowMs) => Rust.RelativeAge(updatedAtMs, nowMs);
}
