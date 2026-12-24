namespace Fondation.App.Settings;

/// <summary>"2 hours ago", as the relative times of the Mac.</summary>
public static class Ago
{
    private static readonly (long Seconds, string Unit)[] Units = [(31_536_000, "year"), (2_592_000, "month"), (604_800, "week"), (86_400, "day"), (3600, "hour"), (60, "minute"), (1, "second")];

    public static string Long(long atMs, long nowMs)
    {
        var gone = Math.Max(0, (nowMs - atMs) / 1000);
        foreach (var (seconds, unit) in Units)
        {
            if (gone < seconds) continue;
            var n = gone / seconds;
            return $"{n} {unit}{(n == 1 ? "" : "s")} ago";
        }
        return "now";
    }
}
