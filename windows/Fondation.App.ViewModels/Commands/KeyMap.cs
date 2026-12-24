using Fondation.App.Core;
using Fondation.App.Settings;
using uniffi.fondation_client_core;

namespace Fondation.App.Commands;

/// <summary>
/// The keys of the commands: the list saved on this device, its file <c>keybindings.json</c> and its copy
/// on the daemon. The rules (defaults, clauses, conflicts) are in the core, <c>logic/keybindings</c>.
/// </summary>
public sealed class KeyMap
{
    internal const string Key = "pref.keybindings";

    /// <summary>
    /// The list of the Windows apps. The Mac keeps its own under <c>keybindings</c>: the default keys differ
    /// (AltGr, terminals), so a Mac without a list must not take ours.
    /// </summary>
    public const string RemoteKey = "keybindings.windows", MacRemoteKey = "keybindings";

    private readonly Prefs prefs;
    private readonly string file;
    private readonly Action<string> log;
    private List<Keybinding> list = [];

    public KeyMap(Prefs prefs, string file, Action<string> log)
    {
        this.prefs = prefs;
        this.file = file;
        this.log = log;
        Load();
        prefs.Changed += key => { if (key == Key) Load(); };
    }

    public string File => file;

    /// <summary>The saved text cannot be read: the defaults are in use, and the user is told.</summary>
    public bool Invalid { get; private set; }

    /// <summary>Raised on the thread of the change.</summary>
    public event Action? Changed;

    /// <summary>The scripts of the open project that have a key.</summary>
    internal Func<List<KeybindingScript>> Scripts { get; set; } = () => [];

    internal IReadOnlyList<Keybinding> List => list;

    /// <summary>The command of a pressed key (<c>ctrl+shift+k</c>) with these variables true, or null.</summary>
    public string? CommandOf(string shortcut, List<string> flags) => Rust.KeybindingCommand(list, Scripts(), shortcut, flags);

    /// <summary>"Ctrl+N", for a menu or a tooltip; null without a key.</summary>
    public string? Hint(string command) => Rust.KeybindingHint(list, command);

    /// <summary>"Go back (Ctrl+[)", or the text alone.</summary>
    public string WithHint(string text, string command) => Hint(command) is { } key ? $"{text} ({key})" : text;

    /// <summary>False when the file could not be written: nothing changed then.</summary>
    internal bool Save(List<Keybinding> next)
    {
        var json = Rust.KeybindingsWrite(next);
        if (!WriteFile(json)) return false;
        prefs.Set(Key, json);
        return true;
    }

    /// <summary>
    /// Takes a file changed by hand since our last write; else, on a device without a list, the one of the
    /// daemon: ours, or a Mac's with Ctrl for Command.
    /// </summary>
    public async Task SyncAsync(ICoreClient core)
    {
        if (FileText() is { } edited && Rust.KeybindingsRead(edited) is { } byHand)
        {
            Save(byHand);
            return;
        }
        if (prefs.Text(Key).Length > 0) return;
        if (await core.GetKvAsync(RemoteKey) is { } ours && Rust.KeybindingsRead(ours) is { } saved) Save(saved);
        else if (await core.GetKvAsync(MacRemoteKey) is { } mac && Rust.KeybindingsFromMac(mac) is { } taken) Save(taken);
    }

    /// <summary>The daemon's answer to our list: 403 means that this connection may only read.</summary>
    public Task<int> PushAsync(ICoreClient core) => core.PutKvAsync(RemoteKey, Rust.KeybindingsWrite(list));

    /// <summary>Makes sure the file is there for an editor.</summary>
    public bool EnsureFile() => System.IO.File.Exists(file) || WriteFile(prefs.Text(Key) is { Length: > 0 } saved ? saved : Rust.KeybindingsWrite(list));

    /// <summary>Back to the keys of the app: the file goes, and the list with the setting.</summary>
    public void Forget()
    {
        try
        {
            System.IO.File.Delete(file);
            System.IO.File.Delete(file + ".stamp");
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { log($"keybindings.json not deleted: {e.GetType().Name}"); }
        Load();
    }

    private void Load()
    {
        var read = Rust.KeybindingsRead(prefs.Text(Key));
        Invalid = read is null;
        list = read ?? Rust.KeybindingDefaults();
        Changed?.Invoke();
    }

    private DateTime written;

    private string? FileText()
    {
        try
        {
            // The time of our own last write is kept beside the file: a later one is the user's.
            var at = System.IO.File.GetLastWriteTimeUtc(file);
            if (!System.IO.File.Exists(file) || at <= (written == default ? ReadStamp() : written).AddSeconds(1)) return null;
            return System.IO.File.ReadAllText(file);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
    }

    private DateTime ReadStamp() =>
        System.IO.File.Exists(file + ".stamp") && long.TryParse(System.IO.File.ReadAllText(file + ".stamp"), out var ticks) ? new DateTime(ticks, DateTimeKind.Utc) : default;

    private bool WriteFile(string json)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(file)!);
            System.IO.File.WriteAllText(file + ".tmp", json);
            System.IO.File.Move(file + ".tmp", file, true);
            written = System.IO.File.GetLastWriteTimeUtc(file);
            System.IO.File.WriteAllText(file + ".stamp", written.Ticks.ToString());
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            log($"keybindings.json not written: {e.GetType().Name}");
            return false;
        }
    }
}

/// <summary>A pressed key as the catalog writes it.</summary>
public static class PressedKey
{
    // By place on the keyboard, as on the Mac: these keys type something else on many layouts.
    private static readonly Dictionary<int, string> ByScanCode = new()
    {
        [0x1A] = "[", [0x1B] = "]", [0x0D] = "=", [0x0C] = "-", [0x33] = ",", [0x34] = ".", [0x35] = "/", [0x27] = ";", [0x28] = "'",
        [0x2B] = "\\", [0x29] = "`",
    };

    // The same on a US keyboard, for a key sent by a program without its place.
    private static readonly Dictionary<int, string> WithoutPlace = new()
    {
        [0xDB] = "[", [0xDD] = "]", [0xBB] = "=", [0xBD] = "-", [0xBE] = ".", [0xBF] = "/", [0xBA] = ";", [0xDE] = "'", [0xDC] = "\\", [0xC0] = "`",
    };

    // By virtual key: arrows, Enter, Space, Tab, the number pad.
    private static readonly Dictionary<int, string> ByKey = new()
    {
        [0x26] = "up", [0x28] = "down", [0x25] = "left", [0x27] = "right", [0x0D] = "enter", [0x20] = "space", [0x09] = "tab",
        [0x6B] = "=", [0x6D] = "-", [0x08] = "backspace", [0x2E] = "delete", [0x24] = "home", [0x23] = "end", [0x21] = "pageup", [0x22] = "pagedown",
    };

    /// <summary>
    /// <c>ctrl+shift+k</c>, or null for a key that is no shortcut: Escape, a modifier alone, AltGr.
    /// </summary>
    public static string? Of(int virtualKey, int scanCode, bool ctrl, bool alt, bool shift, bool altGr = false)
    {
        string key;
        if (ByKey.TryGetValue(virtualKey, out var named)) key = named;
        else if (virtualKey is >= 'A' and <= 'Z') key = ((char)(virtualKey + 32)).ToString();
        else if (virtualKey is >= '0' and <= '9' && !altGr) key = ((char)virtualKey).ToString();
        else if (virtualKey is >= 0x70 and <= 0x7B) key = "f" + (virtualKey - 0x6F);
        // A layout may type a character with AltGr: that is text.
        else if (altGr) return null;
        else if (virtualKey is >= 0x60 and <= 0x69) key = (virtualKey - 0x60).ToString();
        // The key that types a comma on this layout: Settings.
        else if (virtualKey == 0xBC) key = ",";
        else if (ByScanCode.TryGetValue(scanCode, out var placed)) key = placed;
        else if (scanCode == 0 && WithoutPlace.TryGetValue(virtualKey, out var typed)) key = typed;
        else return null;
        if (altGr) return null;
        return (ctrl ? "ctrl+" : "") + (alt ? "alt+" : "") + (shift ? "shift+" : "") + key;
    }
}
