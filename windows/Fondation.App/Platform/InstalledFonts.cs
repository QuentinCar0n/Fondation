using System.Runtime.InteropServices;

namespace Fondation.App.Platform;

/// <summary>The font families of this PC, and which have one width for all letters. Slow the first time: call it off the UI thread.</summary>
internal static class InstalledFonts
{
    private static readonly Lazy<IReadOnlyList<(string Name, bool Fixed)>> All = new(Read);

    public static IReadOnlyList<(string Name, bool Fixed)> List => All.Value;

    private static List<(string, bool)> Read()
    {
        var found = new SortedDictionary<string, bool>(StringComparer.CurrentCultureIgnoreCase);
        var screen = GetDC(0);
        try
        {
            var any = new byte[92];
            any[23] = 1; // DEFAULT_CHARSET: every family, whatever its alphabet.
            EnumFontFamiliesEx(screen, any, (font, _, _, _) =>
            {
                var name = Marshal.PtrToStringUni(font + 28) ?? "";
                // A name with @ is the same font turned for vertical text.
                if (name.Length > 0 && name[0] != '@')
                {
                    found[name] = (Marshal.ReadByte(font, 27) & 3) == 1
                        || name.Contains("mono", StringComparison.OrdinalIgnoreCase) || name.Contains("code", StringComparison.OrdinalIgnoreCase);
                }
                return 1;
            }, 0, 0);
        }
        finally { _ = ReleaseDC(0, screen); }
        return [.. found.Select(f => (f.Key, f.Value))];
    }

    private delegate int FontProc(nint font, nint metric, uint type, nint argument);

    [DllImport("user32.dll")] private static extern nint GetDC(nint window);
    [DllImport("user32.dll")] private static extern int ReleaseDC(nint window, nint dc);
    [DllImport("gdi32.dll", EntryPoint = "EnumFontFamiliesExW")] private static extern int EnumFontFamiliesEx(nint dc, byte[] font, FontProc each, nint argument, uint flags);
}
