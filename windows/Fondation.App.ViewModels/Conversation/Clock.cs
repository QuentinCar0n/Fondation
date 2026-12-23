using System.Globalization;
using Fondation.App.Settings;

namespace Fondation.App.Conversation;

/// <summary>
/// Times in the order of the region of Windows, with the clock the user chose (<c>pref.timeFormat</c>):
/// "3:45 PM", "Dec 13, 15:45".
/// </summary>
public sealed class Clock(Prefs prefs)
{
    public const string Key = "pref.timeFormat";

    private static DateTimeOffset At(long ms) => DateTimeOffset.FromUnixTimeMilliseconds(ms).ToLocalTime();

    private static CultureInfo Culture => CultureInfo.CurrentCulture;

    private string Pattern => prefs.Text(Key) switch
    {
        "12h" => "h:mm tt",
        "24h" => "HH:mm",
        _ => Culture.DateTimeFormat.ShortTimePattern,
    };

    /// <summary>A culture without AM and PM still says them when the user asks for 12 hours.</summary>
    private CultureInfo Words => prefs.Text(Key) == "12h" && Culture.DateTimeFormat.AMDesignator.Length == 0 ? CultureInfo.InvariantCulture : Culture;

    public string Time(long ms) => At(ms).ToString(Pattern, Words);

    /// <summary>"Dec 13, 3:45 PM".</summary>
    public string DayTime(long ms) => $"{Day(ms)}, {Time(ms)}";

    /// <summary>"Dec 13".</summary>
    public static string Day(long ms)
    {
        // The month and the day in the order of the region, the month in short.
        var pattern = Culture.DateTimeFormat.MonthDayPattern.Replace("MMMM", "MMM");
        return At(ms).ToString(pattern, Culture);
    }

    /// <summary>"Saturday, December 13, 2025, 3:45:12 PM", for a tooltip.</summary>
    public string Full(long ms)
    {
        var time = Pattern.Replace("mm", "mm" + Culture.DateTimeFormat.TimeSeparator + "ss");
        return $"{At(ms).ToString("D", Culture)}, {At(ms).ToString(time, Words)}";
    }
}
