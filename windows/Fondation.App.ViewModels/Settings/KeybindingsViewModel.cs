using CommunityToolkit.Mvvm.ComponentModel;
using Fondation.App.Commands;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Settings;

/// <summary>
/// Settings > Keybindings (SettingsKeybindings.swift): the rows by group, the search, a key being
/// recorded, the clauses. The rules are the core's (<c>logic/keybindings</c>). Lives on the UI thread.
/// </summary>
public sealed partial class KeybindingsViewModel : ObservableObject
{
    private readonly AppModel app;

    public KeybindingsViewModel(AppModel app)
    {
        this.app = app;
        Refresh();
        app.Keys.Changed += Refresh;
    }

    [ObservableProperty] public partial string Search { get; set; } = "";

    /// <summary>The row whose next key press is its new shortcut, or null.</summary>
    [ObservableProperty] public partial string? Recording { get; private set; }

    /// <summary>The row just added, until it has a key.</summary>
    [ObservableProperty] public partial string? NewRow { get; private set; }

    /// <summary>The daemon refused our last copy: this connection may only read.</summary>
    [ObservableProperty] public partial bool ReadOnly { get; private set; }

    internal IReadOnlyList<KeybindingGroup> Groups { get; private set; } = [];

    /// <summary>Said under the list, or "".</summary>
    public string Notice => app.Shell.Link.Phase != LinkPhase.Connected ? Texts.Keys_Offline : ReadOnly ? Texts.Keys_ReadOnly : "";

    public event Action? Changed;

    internal IReadOnlyList<KeybindingChoice> Choices => Rust.KeybindingChoices(app.Keys.Scripts());
    internal IReadOnlyList<string> Variables => Rust.WhenVariables([.. app.Keys.List]);

    partial void OnSearchChanged(string value) => Refresh();

    /// <summary>While a key is recorded the keys of the app do nothing.</summary>
    public void Record(string id) => Recording = Recording == id ? null : id;

    public void StopRecording() => Recording = null;

    /// <summary>A key pressed while recording: <c>null</c> is a key that is no shortcut, and is left alone.</summary>
    public bool Pressed(string? shortcut)
    {
        if (Recording is not { } id || shortcut is null) return false;
        Change(id, k => k with { shortcut = shortcut });
        if (NewRow == id) NewRow = null;
        Recording = null;
        return true;
    }

    public void SetWhen(string id, string clause) => Change(id, k => k with { when = clause });

    public void Unassign(string id) => Change(id, k => k with { shortcut = "" });

    /// <summary>Remove, and Reset to default: a row of the defaults goes back to its key.</summary>
    public void Remove(string id) => Save(Rust.KeybindingsRemove([.. app.Keys.List], id), true);

    public void CancelNew()
    {
        if (NewRow is not { } id) return;
        Recording = null;
        NewRow = null;
        Remove(id);
    }

    public void Add(string command, string when)
    {
        var id = Guid.NewGuid().ToString();
        if (!Save(Rust.KeybindingsAdd([.. app.Keys.List], id, command, when), false)) return;
        NewRow = id;
        Recording = id;
    }

    public void OpenFile()
    {
        if (!app.Keys.EnsureFile() || !app.OpenFile(app.Keys.File)) app.Toasts.Show(ToastKind.Error, Texts.Keys_OpenFailed, Texts.Keys_OpenFailedDetail);
    }

    private void Change(string id, Func<Keybinding, Keybinding> change) => Save([.. app.Keys.List.Select(k => k.id == id ? change(k) : k)], false);

    private bool Save(List<Keybinding> next, bool removing)
    {
        if (next.SequenceEqual(app.Keys.List)) return true;
        if (!app.Keys.Save(next))
        {
            app.Toasts.Show(ToastKind.Error, removing ? Texts.Keys_RemoveFailed : Texts.Keys_SaveFailed, removing ? Texts.Keys_RemoveFailedDetail : Texts.Keys_SaveFailedDetail);
            return false;
        }
        _ = Push();
        return true;
    }

    private async Task Push()
    {
        ReadOnly = await app.Keys.PushAsync(app.Core) == 403;
        OnPropertyChanged(nameof(Notice));
    }

    private void Refresh()
    {
        Groups = Rust.KeybindingRows([.. app.Keys.List], app.Keys.Scripts(), Search);
        Changed?.Invoke();
    }
}
