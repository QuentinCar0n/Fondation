using uniffi.fondation_client_core;

namespace Fondation.App.Settings;

/// <summary>
/// The settings of this device that the Mac keeps in UserDefaults, under the same keys. The core's
/// registry knows each key, its type and its default: a key it does not know throws in a debug
/// build. Any thread; <see cref="Changed"/> comes on the thread of the change.
/// </summary>
public sealed class Prefs : IDisposable
{
    private readonly Action<string> log;
    private readonly Listener listener;

    /// <summary>Opens the store in <paramref name="directory"/>. Reads the disk.</summary>
    public Prefs(string directory, Action<string> log) : this(DeviceState.Open(directory), log) { }

    internal Prefs(DeviceState state, Action<string> log)
    {
        State = state;
        this.log = log;
        listener = new Listener(this);
        State.SetSettingsListener(listener);
    }

    /// <summary>For the functions of the core that read the device's settings themselves.</summary>
    internal DeviceState State { get; }

    /// <summary>The key that changed.</summary>
    public event Action<string>? Changed;

    public string Text(string key) => Read(key) switch
    {
        SettingValue.Text t => t.value,
        SettingValue.Json j => j.value,
        _ => "",
    };

    public bool Bool(string key) => Read(key) is SettingValue.Bool { value: true };

    public double Number(string key, double otherwise = 0) => NumberOrNull(key) ?? otherwise;

    /// <summary>Null when nothing is stored and the key has no default: the view keeps its own.</summary>
    public double? NumberOrNull(string key) => Read(key) switch
    {
        SettingValue.Double d => d.value,
        SettingValue.Int i => i.value,
        _ => null,
    };

    /// <summary>False when the value was refused or could not be saved; the reason is in the log.</summary>
    public bool Set(string key, bool value) => Write(key, new SettingValue.Bool(value));

    public bool Set(string key, string value) =>
        Write(key, TypeOf(key) == SettingType.Json ? new SettingValue.Json(value) : new SettingValue.Text(value));

    public bool Set(string key, double value) => Write(key, TypeOf(key) == SettingType.Int
        ? new SettingValue.Int((long)Math.Round(value))
        : new SettingValue.Double(value));

    /// <summary>Back to the default.</summary>
    public void Reset(string key) => Try(key, () => State.RemoveSetting(key));

    /// <summary>Settings > About > Reset: every <c>pref.</c> key back to its default.</summary>
    public void ResetAll() => Try("pref.*", State.ResetDeviceDefaults);

    public void Dispose()
    {
        State.SetSettingsListener(null);
        State.Dispose();
    }

    private SettingValue? Read(string key)
    {
        System.Diagnostics.Debug.Assert(TypeOf(key) is not null, $"{key} is not in the settings registry of the core");
        return State.Setting(key);
    }

    private static SettingType? TypeOf(string key) => FondationClientCoreMethods.SettingSpec(key)?.valueType;

    private bool Write(string key, SettingValue value) => Try(key, () => State.SetSetting(key, value));

    private bool Try(string key, Action act)
    {
        try
        {
            act();
            return true;
        }
        catch (StateException e)
        {
            log($"setting {key} not saved: {e.GetType().Name}");
            return false;
        }
    }

    /// <summary>The core keeps it: it holds the settings weakly, or neither is ever freed.</summary>
    private sealed class Listener(Prefs owner) : SettingsListener
    {
        private readonly WeakReference<Prefs> owner = new(owner);

        public void OnSettingChanged(string key)
        {
            if (owner.TryGetTarget(out var target)) target.Changed?.Invoke(key);
        }
    }
}
