using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Fondation.App.Settings;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Browser;

/// <summary>
/// The profiles of the browser: a folder of the web view for each, with its cookies and its cache. The browser of the panel
/// opens in the default one. Cookies taken from another browser wait here, encrypted for this account of Windows, until
/// their profile opens.
/// </summary>
public sealed class BrowserProfiles(AppModel app, string? root = null)
{
    public const string ListKey = "pref.browser.profiles", DefaultKey = "pref.browser.defaultProfile";
    private readonly string root = root ?? Path.Combine(AppPaths.Root, "browser");

    /// <summary>The folder of this profile cannot be used or changed now: the browser has it open.</summary>
    internal Func<string, bool> InUse { get; set; } = _ => false;

    /// <summary>Empties the cookies and the cache of a profile that is open.</summary>
    internal Func<string, Task>? ClearOpen { get; set; }

    public IReadOnlyList<string> All => Rust.BrowserProfiles(app.Prefs.State);
    public string Default => app.Prefs.Text(DefaultKey) is { Length: > 0 } d && All.Contains(d) ? d : All[0];

    /// <summary>A name may hold what a folder cannot.</summary>
    public string Folder(string profile) => Path.Combine(root, Uri.EscapeDataString(profile).Replace("*", "%2A").TrimEnd('.'));

    private string Waiting(string profile) => Path.Combine(Folder(profile), "imported.bin");

    private void Save(IEnumerable<string> names) => app.Prefs.Set(ListKey, JsonSerializer.Serialize(names));

    /// <summary>False: empty, or there is one with this name.</summary>
    public bool Add(string name)
    {
        name = name.Trim();
        if (name.Length == 0 || All.Contains(name)) return false;
        Save(All.Append(name));
        return true;
    }

    public void AddBlank() => Add(Rust.BlankProfileName([.. All]));

    /// <summary>False: empty, or another one has this name. Its cookies follow.</summary>
    public bool Rename(string old, string name)
    {
        name = name.Trim();
        if (name == old) return true;
        if (name.Length == 0 || All.Contains(name)) return false;
        try { if (Directory.Exists(Folder(old))) Directory.Move(Folder(old), Folder(name)); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            app.Toasts.Show(ToastKind.Error, Texts.Browser_RenameFailed.Fill(("name", old)), Texts.Browser_ProfileInUse);
            return true;
        }
        var wasDefault = Default == old;
        Save(All.Select(p => p == old ? name : p));
        if (wasDefault) app.Prefs.Set(DefaultKey, name);
        return true;
    }

    public void SetDefault(string name) => app.Prefs.Set(DefaultKey, name);

    /// <summary>False: it could not, and a toast says why.</summary>
    public async Task<bool> ClearAsync(string profile)
    {
        try
        {
            if (InUse(profile) && ClearOpen is { } clear) { await clear(profile); File.Delete(Waiting(profile)); }
            else if (Directory.Exists(Folder(profile))) await Task.Run(() => Directory.Delete(Folder(profile), true));
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or InvalidOperationException or System.Runtime.InteropServices.COMException)
        {
            app.Toasts.Show(ToastKind.Error, Texts.Browser_ClearFailed.Fill(("name", profile)), e.Message);
            return false;
        }
    }

    public async Task RemoveAsync(string profile)
    {
        await ClearAsync(profile);
        var rest = All.Where(p => p != profile).ToList();
        if (rest.Count == 0) return;
        var wasDefault = Default == profile;
        Save(rest);
        if (wasDefault) app.Prefs.Set(DefaultKey, rest[0]);
    }

    /// <summary>Keeps cookies for a profile; how many are not over.</summary>
    internal uint Keep(string profile, List<BrowserCookie> cookies)
    {
        var merged = Rust.MergeBrowserCookies(Read(profile), cookies, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        Directory.CreateDirectory(Folder(profile));
        // They sign in to sites: only this account of Windows can read them.
        File.WriteAllBytes(Waiting(profile), ProtectedData.Protect(Encoding.UTF8.GetBytes(merged.json), null, DataProtectionScope.CurrentUser));
        return merged.count;
    }

    private string? Read(string profile)
    {
        try { return Encoding.UTF8.GetString(ProtectedData.Unprotect(File.ReadAllBytes(Waiting(profile)), null, DataProtectionScope.CurrentUser)); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or CryptographicException) { return null; }
    }

    /// <summary>The cookies that waited for this profile. The web view has them now: <see cref="Taken"/> forgets them.</summary>
    internal IReadOnlyList<BrowserCookie> WaitingFor(string profile) => Read(profile) is { } json ? Rust.BrowserCookies(json) : [];

    public void Taken(string profile)
    {
        try { File.Delete(Waiting(profile)); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { app.Log($"browser cookies: {e.GetType().Name}"); }
    }
}

/// <summary>A browser of this PC that cookies can be taken from. The user asks for it, for their own account.</summary>
/// <param name="Process">The name of its program while it runs.</param>
/// <param name="Data">Its folder.</param>
public sealed record CookieSource(string Id, string Name, string Process, string Data, bool Firefox = false)
{
    public bool IsRunning
    {
        get
        {
            var found = System.Diagnostics.Process.GetProcessesByName(Process);
            foreach (var p in found) p.Dispose();
            return found.Length > 0;
        }
    }

    /// <summary>Those that are installed, in the order of the Mac.</summary>
    public static IReadOnlyList<CookieSource> Installed(string? local = null, string? roaming = null)
    {
        local ??= Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        roaming ??= Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        var arc = Directory.Exists(Path.Combine(local, "Packages")) ? Directory.EnumerateDirectories(Path.Combine(local, "Packages"), "TheBrowserCompany.Arc_*").FirstOrDefault() : null;
        return
        [
            .. new CookieSource[]
            {
                new("chrome", "Google Chrome", "chrome", Path.Combine(local, "Google", "Chrome", "User Data")),
                new("arc", "Arc", "Arc", arc is null ? "" : Path.Combine(arc, "LocalCache", "Local", "Arc", "User Data")),
                new("brave", "Brave Browser", "brave", Path.Combine(local, "BraveSoftware", "Brave-Browser", "User Data")),
                new("edge", "Microsoft Edge", "msedge", Path.Combine(local, "Microsoft", "Edge", "User Data")),
                new("firefox", "Firefox", "firefox", Path.Combine(roaming, "Mozilla", "Firefox", "Profiles"), true),
            }.Where(s => s.Data.Length > 0 && Directory.Exists(s.Data)),
        ];
    }
}

/// <summary>Why no cookie could be read; the message is for the user.</summary>
public sealed class CookieReadException(string message) : Exception(message);

/// <summary>Reads the cookies of a <see cref="CookieSource"/>, from a copy of its file.</summary>
internal static class CookieReader
{
    /// <summary>Empty: it has none. Throws <see cref="CookieReadException"/>.</summary>
    public static List<BrowserCookie> Read(CookieSource source)
    {
        var file = source.Firefox
            ? new DirectoryInfo(source.Data).EnumerateDirectories().Select(d => new FileInfo(Path.Combine(d.FullName, "cookies.sqlite"))).Where(f => f.Exists).OrderByDescending(f => f.LastWriteTimeUtc).FirstOrDefault()?.FullName
            : new[] { Path.Combine(source.Data, "Default", "Network", "Cookies"), Path.Combine(source.Data, "Default", "Cookies") }.FirstOrDefault(File.Exists);
        if (file is null) return [];
        var folder = Directory.CreateTempSubdirectory("fondation-cookies-");
        try
        {
            var copy = Path.Combine(folder.FullName, "cookies");
            foreach (var end in new[] { "", "-wal", "-shm" }) if (File.Exists(file + end)) File.Copy(file + end, copy + end);
            List<BrowserCookieRow> rows;
            try { rows = Rust.ReadBrowserCookies(copy, source.Firefox); }
            catch (LogicException) { throw new CookieReadException(Texts.Cookies_Unreadable); }
            if (rows.TrueForAll(r => r.encrypted is null)) return rows.ConvertAll(r => r.cookie);
            return Decrypt(rows, Key(Path.Combine(source.Data, "Local State")), source.Name);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { throw new CookieReadException(e.Message); }
        finally
        {
            try { folder.Delete(true); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }

    /// <summary>The key of the browser, which Windows gives to the account it belongs to.</summary>
    private static byte[] Key(string localState)
    {
        try
        {
            using var json = JsonDocument.Parse(File.ReadAllText(localState));
            var kept = Convert.FromBase64String(json.RootElement.GetProperty("os_crypt").GetProperty("encrypted_key").GetString()!);
            return ProtectedData.Unprotect(kept[5..], null, DataProtectionScope.CurrentUser);
        }
        catch (Exception e) when (e is IOException or JsonException or KeyNotFoundException or FormatException or CryptographicException or ArgumentException or InvalidOperationException)
        {
            throw new CookieReadException(Texts.Cookies_NoKey);
        }
    }

    /// <summary>
    /// Values marked v10 and v11. Those marked v20 are kept by the browser for itself alone: they are left out, and
    /// when there are no others the message says so.
    /// </summary>
    internal static List<BrowserCookie> Decrypt(List<BrowserCookieRow> rows, byte[] key, string browser)
    {
        const int Mark = 3, Nonce = 12, Tag = 16;
        var read = new List<BrowserCookie>();
        var closed = 0;
        using var aes = new AesGcm(key, Tag);
        foreach (var r in rows)
        {
            if (r.encrypted is not { } e) { read.Add(r.cookie); continue; }
            var mark = Encoding.ASCII.GetString(e, 0, Math.Min(Mark, e.Length));
            if (mark is not ("v10" or "v11")) { closed++; continue; }
            if (e.Length < Mark + Nonce + Tag) continue;
            var plain = new byte[e.Length - Mark - Nonce - Tag];
            try { aes.Decrypt(e.AsSpan(Mark, Nonce), e.AsSpan(Mark + Nonce, plain.Length), e.AsSpan(e.Length - Tag), plain); }
            catch (CryptographicException) { continue; }
            if (plain.Length <= r.skip) continue;
            read.Add(r.cookie with { value = Encoding.UTF8.GetString(plain, (int)r.skip, plain.Length - (int)r.skip) });
        }
        if (read.Count == 0 && closed > 0) throw new CookieReadException(Texts.Cookies_Closed.Fill(("browser", browser)));
        return read;
    }
}

/// <summary>"Import cookies from Firefox" (BrowserCookieImportSheet).</summary>
public sealed class CookieImport(AppModel app, BrowserProfiles profiles, CookieSource source)
{
    public enum Step { Choose, Quit, Importing, Done, Failed }

    public CookieSource Source => source;
    public Step At { get; private set; }
    public string Message { get; private set; } = "";

    /// <summary>Null: a new profile.</summary>
    public string? Into { get; set; } = Rust.CanAddBrowserProfile([.. profiles.All]) ? null : profiles.All[0];
    public bool CanAdd => Rust.CanAddBrowserProfile([.. profiles.All]);
    public IReadOnlyList<string> Existing => profiles.All;
    internal Func<bool> IsRunning { get; set; } = () => source.IsRunning;

    public event Action? Changed;

    public void Again() => Go(Step.Choose);

    private void Go(Step step, string message = "")
    {
        (At, Message) = (step, message);
        Changed?.Invoke();
    }

    public async Task StartAsync()
    {
        if (IsRunning()) { Go(Step.Quit); return; }
        Go(Step.Importing);
        var name = Into ?? Rust.ImportedProfileName(source.Name, [.. profiles.All]);
        var machine = app.Core.Shell?.EnvironmentName is { Length: > 0 } n ? n : Texts.Daemon_ThisPc;
        try
        {
            var cookies = await Task.Run(() => CookieReader.Read(source));
            if (cookies.Count == 0) { Go(Step.Done, Texts.Cookies_None); return; }
            var count = await Task.Run(() => profiles.Keep(name, cookies));
            if (Into is null) profiles.Add(name);
            var said = (count == 1 ? Texts.Cookies_ImportedOne : Texts.Cookies_Imported).Fill(("n", count.ToString("N0", System.Globalization.CultureInfo.CurrentCulture)));
            Go(Step.Done, said);
            app.Toasts.Show(ToastKind.Success, said, name);
        }
        catch (Exception e) when (e is CookieReadException or IOException or UnauthorizedAccessException or CryptographicException)
        {
            Go(Step.Failed, Texts.Cookies_Failed.Fill(("machine", machine), ("why", e.Message)));
        }
    }
}
