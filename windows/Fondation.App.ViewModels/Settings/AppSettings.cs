using System.Text.Json;
using System.Text.Json.Serialization;

namespace Fondation.App.Settings;

[JsonConverter(typeof(JsonStringEnumConverter<ThemeMode>))]
public enum ThemeMode { System, Light, Dark }

/// <summary>Place of the main window, in physical pixels of the desktop.</summary>
public sealed record WindowPlace(int X, int Y, int Width, int Height, bool Maximized);

/// <summary>What the app remembers on this PC.</summary>
public sealed record AppSettings
{
    public const double MinSidebar = 200, MaxSidebar = 420;

    public ThemeMode Theme { get; init; } = ThemeMode.System;
    public string Accent { get; init; } = "indigo";
    /// <summary>The Mac's "Boring sidebar": threads in project folders instead of one flat list.</summary>
    public bool GroupByProject { get; init; }
    public double SidebarWidth { get; init; } = 255;
    public bool SidebarVisible { get; init; } = true;
    public string[] CollapsedFolders { get; init; } = [];
    public WindowPlace? Window { get; init; }
    public int? DaemonPort { get; init; }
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
            return s with
            {
                SidebarWidth = Math.Clamp(s.SidebarWidth, AppSettings.MinSidebar, AppSettings.MaxSidebar),
                CollapsedFolders = s.CollapsedFolders ?? [],
            };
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
