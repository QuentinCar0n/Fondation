using System.Diagnostics;
using System.Text.Json;

namespace Fondation.App.Daemon;

/// <summary>
/// A daemon's data folder, as docs/windows-daemon.md and the daemon's own command line read it:
/// <c>daemon.lock</c> held while a daemon owns it, <c>daemon.json</c> with its pid and port,
/// <c>identity.json</c> with the id it answers on /api/health, <c>api-token</c> for local clients.
/// </summary>
public sealed class DaemonFolder(string path)
{
    /// <summary>ERROR_LOCK_VIOLATION as an HRESULT.</summary>
    private const int LockViolation = unchecked((int)0x80070021);

    public string Path { get; } = path;

    /// <summary>%LOCALAPPDATA%\Fondation\data, the folder of the logon task too.</summary>
    public static string DefaultPath => System.IO.Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Fondation", "data");

    /// <summary>
    /// A daemon holds the folder. The lock is not taken, even for a moment: a byte another process
    /// has locked cannot be read.
    /// </summary>
    public bool IsLocked
    {
        get
        {
            try
            {
                using var f = new FileStream(File("daemon.lock"), FileMode.Open, FileAccess.Read,
                    FileShare.ReadWrite | FileShare.Delete, 1);
                _ = f.ReadByte();
                return false;
            }
            catch (IOException e) { return e.HResult == LockViolation; }
            catch (UnauthorizedAccessException) { return false; }
        }
    }

    /// <summary>The port in <c>daemon.json</c>, when the pid it names still runs.</summary>
    public int? LivePort
    {
        get
        {
            if (ReadJson("daemon.json") is not { } json) return null;
            if (!json.TryGetProperty("pid", out var pid) || !pid.TryGetInt32(out var id) || id <= 0) return null;
            if (!json.TryGetProperty("port", out var port) || !port.TryGetInt32(out var p) || p is < 1 or > 65535) return null;
            return IsAlive(id) ? p : null;
        }
    }

    public string? EnvironmentId =>
        ReadJson("identity.json") is { } json && json.TryGetProperty("environment_id", out var id) ? id.GetString() : null;

    /// <summary>
    /// The API token. Only for the daemon <see cref="DaemonProbe.IsDaemonOfAsync"/> recognised: a
    /// stale <c>daemon.json</c> names a port any program may have taken since.
    /// </summary>
    public string? ReadToken() => ReadToken(File("api-token"));

    public static string? ReadToken(string file)
    {
        try { return System.IO.File.ReadAllText(file).Trim() is { Length: > 0 } token ? token : null; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
    }

    private string File(string name) => System.IO.Path.Combine(Path, name);

    private JsonElement? ReadJson(string name)
    {
        try
        {
            using var doc = JsonDocument.Parse(System.IO.File.ReadAllText(File(name)));
            return doc.RootElement.ValueKind == JsonValueKind.Object ? doc.RootElement.Clone() : null;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException) { return null; }
    }

    private static bool IsAlive(int pid)
    {
        try { using var p = Process.GetProcessById(pid); return !p.HasExited; }
        catch (ArgumentException) { return false; }
        // The process exists and belongs to someone else.
        catch (System.ComponentModel.Win32Exception) { return true; }
        catch (InvalidOperationException) { return false; }
    }
}
