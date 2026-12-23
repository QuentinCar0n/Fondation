namespace Fondation.App.Settings;

/// <summary>A rectangle of the desktop, in physical pixels.</summary>
public readonly record struct ScreenArea(int X, int Y, int Width, int Height);

public static class WindowPlacement
{
    // The Mac's: default 1871 x 1113, at least 1120 x 700.
    public const int DefaultWidth = 1871, DefaultHeight = 1113, MinWidth = 1120, MinHeight = 700;

    /// <summary>
    /// Where the window opens: the remembered place when it still shows on one of
    /// <paramref name="areas"/> (the work area of each display, the main one first), moved and cut to
    /// fit in it; else the default size, centered on the main one. Sizes grow with <paramref name="scale"/>.
    /// </summary>
    public static ScreenArea Restore(WindowPlace? saved, IReadOnlyList<ScreenArea> areas, double scale)
    {
        var main = areas[0];
        if (saved is not null)
        {
            var home = areas.OrderByDescending(a => Overlap(a, saved)).First();
            // At least a grip of 100 pixels in both directions, else the display is gone.
            if (Overlap(home, saved) >= 100L * 100)
            {
                var sw = Math.Min(saved.Width, home.Width);
                var sh = Math.Min(saved.Height, home.Height);
                return new ScreenArea(
                    Math.Clamp(saved.X, home.X, home.X + home.Width - sw), Math.Clamp(saved.Y, home.Y, home.Y + home.Height - sh), sw, sh);
            }
        }
        var w = Math.Min((int)(DefaultWidth * scale), main.Width * 9 / 10);
        var h = Math.Min((int)(DefaultHeight * scale), main.Height * 9 / 10);
        return new ScreenArea(main.X + (main.Width - w) / 2, main.Y + (main.Height - h) / 2, w, h);
    }

    private static long Overlap(ScreenArea a, WindowPlace w)
    {
        long x = Math.Min(a.X + a.Width, w.X + w.Width) - Math.Max(a.X, w.X);
        long y = Math.Min(a.Y + a.Height, w.Y + w.Height) - Math.Max(a.Y, w.Y);
        return x <= 0 || y <= 0 ? 0 : x * y;
    }
}
