namespace Fondation.App.Theme;

/// <summary>The accent palettes of the Apple apps (AccentPalette.swift), same ids and values.</summary>
public sealed record AccentPalette(string Id, string Name, uint Light, uint Dark)
{
    /// <summary>In the order they are shown: cold to warm, then neutral.</summary>
    public static readonly IReadOnlyList<AccentPalette> All =
    [
        new("indigo", "Indigo", 0x4353D6, 0x8EA5FD),
        new("tide", "Tide", 0x006D9B, 0x67C4F2),
        new("sage", "Sage", 0x267543, 0x7CD194),
        new("saffron", "Saffron", 0x905D00, 0xFCBE62),
        new("clay", "Clay", 0xB04613, 0xF59A76),
        new("rose", "Rose", 0xBE2357, 0xF290A2),
        new("amethyst", "Amethyst", 0x7D40C8, 0xBE9DF7),
        new("graphite", "Graphite", 0x393D45, 0xDADEE5),
    ];

    public static AccentPalette Default => All[0];

    public static AccentPalette Resolve(string? id) => All.FirstOrDefault(p => p.Id == id) ?? Default;

    public uint Accent(bool dark) => dark ? Dark : Light;
}

/// <summary>The colors that depend on the accent, computed as FStyle does.</summary>
public sealed record AccentTokens(uint Accent, uint OnAccent, uint AccentSoft, uint SelectedRow, uint Bubble)
{
    public static AccentTokens Of(AccentPalette palette, bool dark)
    {
        var a = palette.Accent(dark);
        return new AccentTokens(
            a,
            AccentMath.BestOn(a),
            AccentMath.Mix(dark ? 0x161618u : 0xFFFFFFu, a, dark ? 0.22 : 0.12),
            AccentMath.Mix(dark ? 0x2E2E30u : 0xEAEAEBu, a, dark ? 0.14 : 0.10),
            AccentMath.Mix(dark ? 0x1E1E1Eu : 0xF0F0F0u, a, dark ? 0.06 : 0.05));
    }
}

/// <summary>Color arithmetic in 8 bit sRGB (AccentMath of AccentPalette.swift).</summary>
public static class AccentMath
{
    public const uint Ink = 0x0E0E10;

    public static double Luminance(uint c)
    {
        static double F(uint v) { var s = v / 255.0; return s <= 0.04045 ? s / 12.92 : Math.Pow((s + 0.055) / 1.055, 2.4); }
        return 0.2126 * F(c >> 16 & 0xFF) + 0.7152 * F(c >> 8 & 0xFF) + 0.0722 * F(c & 0xFF);
    }

    /// <summary>WCAG contrast ratio, 1 to 21.</summary>
    public static double Contrast(uint a, uint b)
    {
        var (la, lb) = (Luminance(a), Luminance(b));
        return (Math.Max(la, lb) + 0.05) / (Math.Min(la, lb) + 0.05);
    }

    /// <summary>White or near-black ink, the one that reads best on <paramref name="background"/>.</summary>
    public static uint BestOn(uint background) =>
        Contrast(background, 0xFFFFFF) >= Contrast(background, Ink) ? 0xFFFFFF : Ink;

    /// <summary>Linear mix of <paramref name="a"/> towards <paramref name="b"/>.</summary>
    public static uint Mix(uint a, uint b, double t)
    {
        uint M(int shift)
        {
            double x = a >> shift & 0xFF, y = b >> shift & 0xFF;
            return (uint)Math.Round(x + (y - x) * t, MidpointRounding.AwayFromZero) << shift;
        }
        return M(16) | M(8) | M(0);
    }
}
