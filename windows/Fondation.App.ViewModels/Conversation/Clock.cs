using System.Globalization;
using Fondation.App.Chats;
using Fondation.App.Settings;

namespace Fondation.App.Conversation;

/// <summary>
/// Times in the order of the region of Windows, with the clock the user chose (<c>pref.timeFormat</c>):
/// "3:45 PM", "Dec 13, 15:45".
/// </summary>
public sealed class Clock(Prefs prefs)
{
    public const string Key = "pref.timeFormat";

    private static CultureInfo Culture => CultureInfo.CurrentCulture;

    public string Time(long ms) => WallClock.Time(prefs, WallClock.Local(ms));

    /// <summary>"Dec 13, 3:45 PM".</summary>
    public string DayTime(long ms) => $"{Day(ms)}, {Time(ms)}";

    /// <summary>"Dec 13".</summary>
    public static string Day(long ms)
    {
        // The month and the day in the order of the region, the month in short.
        var pattern = Culture.DateTimeFormat.MonthDayPattern.Replace("MMMM", "MMM");
        return WallClock.Local(ms).ToString(pattern, Culture);
    }

    /// <summary>"Saturday, December 13, 2025, 3:45:12 PM", for a tooltip.</summary>
    public string Full(long ms)
    {
        var at = WallClock.Local(ms);
        var time = prefs.Text(Key) switch
        {
            "12h" => at.ToString("h:mm:ss tt", CultureInfo.InvariantCulture),
            "24h" => at.ToString("HH:mm:ss", CultureInfo.InvariantCulture),
            _ => at.ToString("T", Culture),
        };
        return $"{at.ToString("D", Culture)}, {time}";
    }
}
