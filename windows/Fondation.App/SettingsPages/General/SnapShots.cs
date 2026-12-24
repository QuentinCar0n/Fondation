using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using Fondation.App.Commands;
using Fondation.App.Conversation;
using Fondation.App.Platform;
using Microsoft.UI.Xaml;

namespace Fondation.App.SettingsPages;

/// <summary>The shortcut of the snapshots: a combination as the key map writes it, both Shift keys, or none (SnapShotShortcut).</summary>
public sealed record SnapShortcut([property: JsonPropertyName("spec")] string Spec, [property: JsonPropertyName("keyCode")] uint KeyCode = 0)
{
    public const string Key = "pref.snapshots.shortcut";
    public static readonly SnapShortcut BothShift = new("both-shift-keys"), None = new("none");

    [JsonIgnore] public bool IsPair => Spec == BothShift.Spec;
    [JsonIgnore] public bool IsNone => Spec == None.Spec;
    [JsonIgnore] public string Label => IsPair ? Texts.Snap_BothShift : Rust.KeybindingLabel(Spec);
    [JsonIgnore] public IReadOnlyList<string> Caps => IsPair ? ["Shift", "Shift"] : Rust.KeybindingCaps(Spec);

    public string Json => JsonSerializer.Serialize(this);

    public static SnapShortcut Read(string json)
    {
        try { return json.Length == 0 ? BothShift : JsonSerializer.Deserialize<SnapShortcut>(json) is { Spec.Length: > 0 } s ? s : BothShift; }
        catch (JsonException) { return BothShift; }
    }

    /// <summary>The combination for Windows: modifiers and virtual key; null when no key of this keyboard gives it.</summary>
    internal (uint Modifiers, uint Key)? Combination()
    {
        var parts = Spec.Split('+');
        bool ctrl = parts.Contains("ctrl"), alt = parts.Contains("alt"), shift = parts.Contains("shift");
        for (var vk = 1; vk < 255; vk++)
        {
            if (PressedKey.Of(vk, (int)MapVirtualKey((uint)vk, 0), ctrl, alt, shift) == Spec) return ((alt ? 1u : 0) | (ctrl ? 2u : 0) | (shift ? 4u : 0), (uint)vk);
        }
        return null;
    }

    [DllImport("user32.dll", EntryPoint = "MapVirtualKeyW")] private static extern uint MapVirtualKey(uint code, uint kind);
}

/// <summary>
/// Takes the window in front with a shortcut and puts it in the open draft (SnapShotService). One for the app;
/// lives on the UI thread.
/// </summary>
public sealed class SnapShots : IDisposable
{
    public const string Enabled = "pref.snapshots.enabled", Verified = "pref.snapshots.accessVerified", Sound = "pref.snapshots.sound", FlashKey = "pref.snapshots.flash",
        Animations = "pref.snapshots.animations", WithText = "pref.snapshots.includeAccessibility";

    private readonly AppServices services;
    private GlobalShortcut? registered;
    private bool suspended, working;

    public SnapShots(AppServices services)
    {
        this.services = services;
        services.Prefs.Changed += key => { if (key is Enabled or Verified or SnapShortcut.Key) services.Post(Apply); };
        Apply();
    }

    /// <summary>What went wrong with the last capture, or "".</summary>
    public string LastError { get; private set; } = "";

    /// <summary>Why the shortcut does not work, or "".</summary>
    public string ShortcutError { get; private set; } = "";
    public bool Ready => registered is not null;
    public bool Captured { get; private set; }
    public event Action? Changed;

    public SnapShortcut Shortcut => SnapShortcut.Read(services.Prefs.Text(SnapShortcut.Key));

    /// <summary>On unless it was turned off; the first capture has to work before the shortcut listens.</summary>
    public bool IsOn => services.Prefs.State.StoredSetting(Enabled) is null || services.Prefs.Bool(Enabled);
    public bool IsVerified => services.Prefs.Bool(Verified);

    /// <summary>While a new shortcut is recorded the old one is silent.</summary>
    public bool Suspended
    {
        set { suspended = value; Apply(); }
    }

    public void Apply()
    {
        registered?.Dispose();
        registered = null;
        ShortcutError = "";
        if (IsOn && IsVerified && !suspended && !Shortcut.IsNone) (registered, ShortcutError) = Register(Shortcut, () => services.Post(() => _ = CaptureAsync()));
        Changed?.Invoke();
    }

    /// <summary>Null when the shortcut is free; it is taken and given back at once.</summary>
    public string? Check(SnapShortcut shortcut)
    {
        if (shortcut.IsPair) return null;
        var (made, error) = Register(shortcut, () => { });
        made?.Dispose();
        return error.Length == 0 ? null : error;
    }

    private static (GlobalShortcut?, string) Register(SnapShortcut shortcut, Action pressed)
    {
        var error = 0;
        var made = shortcut.IsPair ? GlobalShortcut.BothShift(pressed, out error)
            : shortcut.Combination() is { } c ? GlobalShortcut.Combination(c.Modifiers, c.Key, pressed, out error) : null;
        return (made, made is not null ? "" : error == 1409 ? Texts.Snap_Taken : Texts.Snap_CheckFailed);
    }

    public static string Folder => Path.Combine(Settings.AppPaths.Root, "SnapShots");

    /// <param name="own">The test of the setup: our own window, which goes in no draft.</param>
    public async Task<bool> CaptureAsync(bool own = false)
    {
        if (working) return false;
        working = true;
        try
        {
            var window = own ? services.MainWindowHandle() : WindowCapture.Foreground();
            if (window == 0) return Fail(Texts.Snap_OwnWindow);
            CaptureEffects.Play(services.Prefs.Text(Sound));
            var shot = await Task.Run(() => WindowCapture.Take(window));
            if (shot is null) return Fail(Texts.Snap_NoWindow);
            var name = Path.Combine(Folder, $"{shot.App} {DateTime.Now.ToString("yyyy-MM-dd'T'HH.mm.ss", CultureInfo.InvariantCulture)}");
            var files = new List<string> { name + ".png" };
            try
            {
                Directory.CreateDirectory(Folder);
                await shot.SaveAsync(files[0]);
                if (!own && services.Prefs.Bool(WithText) && await Task.Run(() => WindowText.Read(window)) is { Length: > 0 } text)
                {
                    await File.WriteAllTextAsync(name + ".txt", text);
                    files.Add(name + ".txt");
                }
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or COMException) { return Fail(Texts.Snap_NotSaved); }
            if (services.Prefs.Bool(FlashKey) && !Theme.Motion.Reduced) CaptureEffects.Flash(shot);
            if (!own)
            {
                WindowCapture.WithInputOfForeground(services.ShowWindow);
                if (services.Prefs.Bool(Animations) && !Theme.Motion.Reduced) CaptureEffects.Fly(shot, services.MainWindowHandle());
                foreach (var f in files) (services.Conversation.Composer as IComposerDoor)?.Attach(f);
            }
            LastError = "";
            Captured |= !own;
            if (!IsVerified) services.Prefs.Set(Verified, true);
            Changed?.Invoke();
            return true;
        }
        catch (Exception e) when (e is ExternalException or OutOfMemoryException) { return Fail(Texts.Snap_Failed.Fill(("error", e.Message))); }
        finally { working = false; }
    }

    private bool Fail(string what)
    {
        LastError = what;
        services.Log($"snapshot: {what}");
        Changed?.Invoke();
        return false;
    }

    public void Dispose() => registered?.Dispose();
}
