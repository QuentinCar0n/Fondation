using System.Globalization;
using Fondation.App.Settings;
using uniffi.fondation_client_core;

namespace Fondation.App.Chats;

/// <summary>Hours and days in the format of the setting Time format, and the instants of the snooze choices.</summary>
public static class WallClock
{
    /// <summary>"6:00 PM" or "18:00".</summary>
    public static string Time(Prefs prefs, DateTime at) => prefs.Text("pref.timeFormat") switch
    {
        "12h" => at.ToString("h:mm tt", CultureInfo.InvariantCulture),
        "24h" => at.ToString("HH:mm", CultureInfo.InvariantCulture),
        _ => at.ToString("t", CultureInfo.CurrentCulture),
    };

    /// <summary>"Mon 9:00 AM".</summary>
    public static string DayAndTime(Prefs prefs, DateTime at) => $"{at.ToString("ddd", CultureInfo.InvariantCulture)} {Time(prefs, at)}";

    public static DateTime Local(long ms) => DateTimeOffset.FromUnixTimeMilliseconds(ms).ToLocalTime().DateTime;

    public static long Ms(DateTime local) => new DateTimeOffset(DateTime.SpecifyKind(local, DateTimeKind.Unspecified), TimeZoneInfo.Local.GetUtcOffset(local)).ToUnixTimeMilliseconds();

    /// <summary>When a snoozed thread comes back: "6:00 PM", "Tomorrow 9:00 AM", "Mon 9:00 AM", "Indefinitely".</summary>
    public static string Wake(Prefs prefs, long untilMs, long nowMs)
    {
        if (Rust.IsSnoozedIndefinitely(untilMs)) return Texts.Snooze_Indefinitely;
        var (at, today) = (Local(untilMs), Local(nowMs).Date);
        if (at.Date == today) return Time(prefs, at);
        return at.Date == today.AddDays(1) ? Texts.Snooze_TomorrowAt.Fill(("time", Time(prefs, at))) : DayAndTime(prefs, at);
    }

    /// <summary>The choices of the Snooze menu: the words, the hour at the right, the instant.</summary>
    public static IReadOnlyList<(string Label, string Detail, long UntilMs)> Snoozes(Prefs prefs, long nowMs)
    {
        var now = Local(nowMs);
        return [.. Rust.SnoozePresets(prefs.Text("pref.threads.snoozeOptions"), (byte)now.DayOfWeek, (uint)now.TimeOfDay.TotalSeconds).Select(p =>
        {
            var until = p.afterMinutes is { } minutes ? nowMs + minutes * 60_000 : Ms(now.Date.AddDays(p.day).AddMinutes(p.minuteOfDay));
            var at = Local(until);
            return (p.label, p.withWeekday ? DayAndTime(prefs, at) : Time(prefs, at), until);
        })];
    }
}
