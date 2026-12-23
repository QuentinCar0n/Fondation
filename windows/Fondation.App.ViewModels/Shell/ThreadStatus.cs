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
        "starting" or "running" or "compacting" or "awaiting_checkpoint" => ThreadStatus.Working,
        "failed" => ThreadStatus.Failed,
        "completed" when nowMs - updatedAtMs < DoneForMs => ThreadStatus.Done,
        _ => ThreadStatus.Age,
    };

    public static string Word(ThreadStatus status) => status switch
    {
        ThreadStatus.NeedsYou => "Needs you",
        ThreadStatus.Working => "Working",
        ThreadStatus.Failed => "Failed",
        ThreadStatus.Done => "Done",
        _ => "",
    };

    /// <summary>"now", "5m", "3h", "2d".</summary>
    public static string Age(long updatedAtMs, long nowMs)
    {
        var s = Math.Max(0, (nowMs - updatedAtMs) / 1000);
        return s < 60 ? "now" : s < 3600 ? $"{s / 60}m" : s < 86400 ? $"{s / 3600}h" : $"{s / 86400}d";
    }
}
