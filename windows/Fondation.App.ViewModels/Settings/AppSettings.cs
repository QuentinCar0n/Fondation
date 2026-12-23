using System.Text.Json;

namespace Fondation.App.Settings;

/// <summary>Place of the main window, in physical pixels of the desktop.</summary>
public sealed record WindowPlace(int X, int Y, int Width, int Height, bool Maximized);

/// <summary>
/// What only the Windows app keeps on this PC. A setting that the Mac has too goes in <see cref="Prefs"/>
/// under its key.
/// </summary>
public sealed record AppSettings
{
    public const double MinSidebar = 200, MaxSidebar = 420, UsualSidebar = 255;

    public string[] CollapsedFolders { get; init; } = [];
    public WindowPlace? Window { get; init; }
    public int? DaemonPort { get; init; }

    /// <summary>The last settings the daemon gave, as JSON: see <see cref="Settings.DaemonSettings"/>.</summary>
    public string? DaemonSettings { get; init; }

    /// <summary>The user was told once that closing the window leaves the app beside the clock.</summary>
    public bool ToldAboutTray { get; init; }
}

/// <summary>
/// The settings file. A change is written at once; a file that cannot be read gives the defaults,
/// one that cannot be written keeps the change for this run only.
/// </summary>
public sealed class SettingsStore
{
    private static readonly JsonSerializerOptions Json = new() { WriteIndented = true };
    private readonly string file;
    private readonly Action<string> log;
    private readonly object gate = new();

    public SettingsStore(string file, Action<string> log)
    {
        this.file = file;
        this.log = log;
        Current = Load();
    }

    public AppSettings Current { get; private set; }

    /// <summary>Raised on the thread of the change.</summary>
    public event Action<AppSettings>? Changed;

    public void Update(Func<AppSettings, AppSettings> change)
    {
        AppSettings next;
        lock (gate)
        {
            next = change(Current);
            if (next == Current) return;
            Current = next;
            Save(next);
        }
        Changed?.Invoke(next);
    }

    private AppSettings Load()
    {
        try
        {
            var s = JsonSerializer.Deserialize<AppSettings>(File.ReadAllText(file)) ?? new AppSettings();
            return s with { CollapsedFolders = s.CollapsedFolders ?? [] };
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException) { return new AppSettings(); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException)
        {
            log($"settings not read, defaults used: {e.Message}");
            return new AppSettings();
        }
    }

    private void Save(AppSettings settings)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(file)!);
            File.WriteAllText(file + ".tmp", JsonSerializer.Serialize(settings, Json));
            File.Move(file + ".tmp", file, true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { log($"settings not saved: {e.Message}"); }
    }
}
