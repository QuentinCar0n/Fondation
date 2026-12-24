using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Devices;

/// <summary>
/// The devices of the attached machine: the panel, the device over the chat, what an agent opens. The state and its rules
/// are in the core (<see cref="DevicePanel"/>). Lives on the UI thread.
/// </summary>
public sealed class DevicesModel(AppModel app)
{
    /// <summary>What a machine announces when it can list devices.</summary>
    public const string Feature = "simulators";
    private DevicePanel? panel;
    private Uri? machine;

    public event Action? Changed;

    /// <summary>False: this machine has no device routes, as fondationd on Windows today.</summary>
    public bool Available => app.Core.Shell?.Machine is not { Capabilities: { Count: > 0 } known } || known.Contains(Feature);

    internal FondationClient? Client => app.Core.Native;

    /// <summary>One for each machine; null: the app is closing.</summary>
    internal DevicePanel? Panel
    {
        get
        {
            if (app.Core.Native is not { } client) return null;
            if (panel is not null && machine == app.Core.BaseUrl) return panel;
            machine = app.Core.BaseUrl;
            return panel = new DevicePanel(client, app.Prefs.State, Environment.MachineName, new Observer(this));
        }
    }

    internal DevicePanelView? View => Panel?.View();

    /// <summary>The device over the chat, once it was asked for.</summary>
    internal string? Floating => panel?.View().floatingId;

    /// <summary>While the panel shows: opens it, then looks every two seconds.</summary>
    public async Task FollowAsync(CancellationToken stop)
    {
        if (!Available || Panel is not { } p) return;
        try
        {
            await p.Opened();
            _ = p.RefreshHosts(false);
            while (!stop.IsCancellationRequested)
            {
                await Task.Delay(TimeSpan.FromSeconds(2), stop);
                await p.Tick();
            }
        }
        catch (Exception e) when (e is OperationCanceledException or ObjectDisposedException) { }
    }

    internal static string Words(string text) => Rust.DeviceTextOnWindows(text);

    private sealed class Observer(DevicesModel owner) : DevicePanelObserver
    {
        private readonly WeakReference<DevicesModel> owner = new(owner);

        public void OnChange()
        {
            if (owner.TryGetTarget(out var m)) m.Post();
        }
    }

    private void Post() => app.Post(() => Changed?.Invoke());
}

/// <summary>A device that is open: what it says of itself, its log, what is sent to it (DeviceOpenView). Lives on the UI thread.</summary>
public sealed class OpenDevice
{
    private readonly AppModel app;
    private readonly DevicesModel devices;
    private readonly DeviceInputs? inputs;

    internal OpenDevice(AppModel app, DevicesModel devices, DeviceInfo device)
    {
        (this.app, this.devices, Device) = (app, devices, device);
        if (devices.Client is { } client) inputs = new DeviceInputs(client, device.id);
    }

    public event Action? Changed;
    internal DeviceInfo Device { get; }
    internal DeviceDetail? Detail { get; private set; }
    internal IReadOnlyList<DeviceEvent> Events { get; private set; } = [];
    public string Orientation { get; private set; } = "portrait";

    /// <summary>The raw error of the last action, and as a person reads it.</summary>
    public string? Error { get; private set; }
    public string ErrorText => DevicesModel.Words(Rust.DeviceErrorText(Error ?? ""));
    public string? Saved { get; private set; }
    public bool Pending { get; private set; }
    public bool Capturing { get; private set; }

    /// <summary>Taps, swipes and text work: the tools are there.</summary>
    public bool CanTouch => devices.View?.toolsText is null;

    private void Tell() => Changed?.Invoke();

    public async Task LoadAsync(bool detail = true)
    {
        if (devices.Client is not { } client) return;
        if (detail && await client.DeviceDetail(Device.id) is { } d) Detail = d;
        if (await client.DeviceEvents(Device.id) is { } e) Events = e;
        Tell();
    }

    public void DismissError() { Error = null; Tell(); }

    internal async Task<bool> SendAsync(DeviceInput input)
    {
        if (inputs is null) return false;
        Error = CanTouch ? await inputs.Send(input) : Rust.DeviceInputUnavailable();
        var sent = Error is null;
        Tell();
        if (sent) _ = LoadAsync(false);
        return sent;
    }

    public async Task RotateAsync()
    {
        var turn = Rust.RotateDevice(Orientation);
        if (!await SendAsync(turn.input)) return;
        Orientation = turn.orientation;
        Tell();
    }

    public async Task TypeAsync(string text, bool enter)
    {
        List<DeviceInput> all = enter ? Rust.DeviceTypeAndReturn(text) : [new DeviceInput.Text(text)];
        foreach (var i in all) if (!await SendAsync(i)) return;
    }

    /// <summary>True: it worked.</summary>
    internal async Task<bool> ActAsync(DeviceAction action)
    {
        if (devices.Client is not { } client || Pending) return false;
        Pending = true;
        Tell();
        Error = await client.DeviceAction(Device.id, action);
        Pending = false;
        await LoadAsync();
        return Error is null;
    }

    /// <summary>"Save screenshot", in this folder.</summary>
    public async Task CaptureAsync(string? folder)
    {
        if (devices.Client is not { } client || Capturing) return;
        Capturing = true;
        Tell();
        var shot = await client.DeviceScreenshot(Device.id, Device.name, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        (Error, Saved) = (shot.error, null);
        if (shot.png is { } png && folder is not null)
        {
            try
            {
                await File.WriteAllBytesAsync(Path.Combine(folder, shot.fileName), png);
                Saved = shot.fileName;
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Error = e.Message; }
        }
        Capturing = false;
        Tell();
    }
}
