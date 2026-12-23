namespace Fondation.App.Conversation;

/// <summary>The column of the messages and of the composer (columnLayout of FondationMacApp.swift).</summary>
public static class ColumnWidths
{
    public const string Key = "pref.appearance.chatWidth";
    private const double Card = 280, CardEdge = 12, CardGap = 32;

    /// <summary>Its left edge and its width in a pane this wide.</summary>
    /// <param name="pane">The width of the pane.</param>
    /// <param name="setting"><c>compact</c>, <c>comfortable</c>, <c>wide</c> or <c>full</c>.</param>
    /// <param name="card">The details card stands at the right: the column stays clear of it.</param>
    public static (double Left, double Width) Of(double pane, string setting, bool card = false)
    {
        var most = setting switch { "compact" => 600, "wide" => 1152, "full" => double.MaxValue, _ => 736 };
        var gutter = pane < 640 ? 24 : 48;
        var width = Math.Max(280, Math.Min(most, pane - 2 * gutter));
        if (card)
        {
            var right = pane - CardEdge - Card - CardGap;
            // Narrower on both sides, still in the middle, as long as it stays readable.
            var clear = Math.Min(width, 2 * (right - pane / 2));
            if (clear < 420)
            {
                width = Math.Max(320, Math.Min(most, right - 48));
                return (Math.Max(0, Math.Min(48, right - width)), width);
            }
            width = clear;
        }
        return (Math.Max(0, Math.Round((pane - width) / 2)), width);
    }
}
