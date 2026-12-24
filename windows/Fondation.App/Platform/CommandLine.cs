using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace Fondation.App.Platform;

/// <summary>
/// The command <c>fondationd</c> for the terminals of this account: a small .cmd that starts the program beside
/// the app, in a folder of the account that its PATH names. No administrator rights, and nothing to copy again
/// when the app is updated in place.
/// </summary>
internal static partial class CommandLine
{
    /// <param name="Source">The daemon to start, or null when the app has none.</param>
    /// <param name="Other">Another fondationd that a new terminal finds first.</param>
    public sealed record State(string? Source, bool Installed, bool OnPath, string? Other);

    private static readonly string Folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Fondation", "bin");
    public static string Link => Path.Combine(Folder, "fondationd.cmd");

    private static string? Source => Path.Combine(AppContext.BaseDirectory, "fondationd.exe") is var file && File.Exists(file) ? file : null;

    public static State Look()
    {
        // A new terminal reads the PATH of the PC, then the one of the account.
        var folders = Folders(Environment.GetEnvironmentVariable("PATH", EnvironmentVariableTarget.Machine)).Concat(Folders(UserPath())).ToList();
        var mine = folders.FindIndex(IsMine);
        var before = mine < 0 ? folders : folders.Take(mine);
        var other = before.SelectMany(f => new[] { "fondationd.exe", "fondationd.cmd" }.Select(n => Path.Combine(f, n)))
            .FirstOrDefault(p => { try { return File.Exists(p); } catch (ArgumentException) { return false; } });
        return new(Source, File.Exists(Link), mine >= 0, other);
    }

    /// <summary>Null, or what went wrong.</summary>
    public static string? Install() => Try(() =>
    {
        Directory.CreateDirectory(Folder);
        File.WriteAllText(Link, $"@\"{Source}\" %*\r\n", new System.Text.UTF8Encoding(false));
        SetPath(on: true);
    });

    public static string? AddToPath() => Try(() => SetPath(on: true));

    public static string? Remove() => Try(() =>
    {
        File.Delete(Link);
        SetPath(on: false);
    });

    private static bool IsMine(string folder) => folder.TrimEnd('\\').Equals(Folder, StringComparison.OrdinalIgnoreCase);

    private static IEnumerable<string> Folders(string? path) =>
        (path ?? "").Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).Select(Environment.ExpandEnvironmentVariables);

    /// <summary>As it is written, with its %NAMES%: they must not be replaced by their values.</summary>
    private static string UserPath()
    {
        using var key = Registry.CurrentUser.OpenSubKey("Environment");
        return key?.GetValue("Path", "", RegistryValueOptions.DoNotExpandEnvironmentNames) as string ?? "";
    }

    private static void SetPath(bool on)
    {
        using var key = Registry.CurrentUser.CreateSubKey("Environment");
        var parts = UserPath().Split(';', StringSplitOptions.RemoveEmptyEntries).ToList();
        var has = parts.Any(p => IsMine(Environment.ExpandEnvironmentVariables(p.Trim())));
        if (has == on) return;
        if (on) parts.Add(Folder); else parts.RemoveAll(p => IsMine(Environment.ExpandEnvironmentVariables(p.Trim())));
        key.SetValue("Path", string.Join(';', parts), RegistryValueKind.ExpandString);
        // The programs that are open, File Explorer first, read the variables again.
        SendMessageTimeout(0xFFFF, 0x1A, 0, "Environment", 2, 2000, out _);
    }

    private static string? Try(Action act)
    {
        try { act(); return null; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.SecurityException) { return e.Message; }
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "SendMessageTimeoutW")]
    private static extern nint SendMessageTimeout(nint window, uint message, nint w, string l, uint flags, uint timeout, out nint result);
}
