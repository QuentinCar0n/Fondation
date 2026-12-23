namespace Fondation.App.Settings;

/// <summary>
/// The app's own files: <c>%LOCALAPPDATA%\Fondation\app</c>, beside the daemon's <c>data</c> and
/// <c>logs</c>. <c>FONDATION_APP_DIR</c> gives another folder (development, tests).
/// </summary>
public static class AppPaths
{
    public static string Root { get; } =
        Environment.GetEnvironmentVariable("FONDATION_APP_DIR") is { Length: > 0 } dir
            ? Path.GetFullPath(dir)
            : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Fondation", "app");

    public static string Settings => Path.Combine(Root, "settings.json");
    /// <summary>The core's cache. One client at a time may use it: the app runs once per account.</summary>
    public static string Core => Path.Combine(Root, "core");
    public static string Secrets => Path.Combine(Root, "secrets");
    public static string Keybindings => Path.Combine(Root, "keybindings.json");
    public static string Log => Path.Combine(Root, "app.log");
}

/// <summary>The app's log. Above 5 MiB it is renamed to app.log.1 at the next start.</summary>
public sealed class AppLog(string file)
{
    private const long MaxBytes = 5 << 20;
    private readonly object gate = new();
    private bool opened;

    /// <summary>Never a token, nor the text of a message.</summary>
    public void Write(string message)
    {
        lock (gate)
        {
            try
            {
                if (!opened)
                {
                    Directory.CreateDirectory(Path.GetDirectoryName(file)!);
                    if (File.Exists(file) && new FileInfo(file).Length > MaxBytes) File.Move(file, file + ".1", true);
                    opened = true;
                }
                File.AppendAllText(file, $"{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff} {message}{Environment.NewLine}");
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }
}
