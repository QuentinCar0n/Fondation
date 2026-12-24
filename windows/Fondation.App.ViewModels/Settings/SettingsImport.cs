using System.Text.Json;
using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Settings;

/// <summary>
/// The settings of another coding app: a plan the daemon makes, its values, and the preferences of the desktop
/// app, which this app takes from the store of the daemon. Lives on the UI thread.
/// </summary>
public sealed class SettingsImport(AppModel app)
{
    private const string Path = "/api/import/settings", PrefsKey = "import.source.clientPrefs";

    /// <summary>What the last import or its undo did, or "".</summary>
    public string Result { get; private set; } = "";

    internal async Task<ImportPlan?> PreviewAsync()
    {
        var answer = await app.Core.PostAsync(Path, new { dry_run = true });
        var plan = answer.Ok ? Rust.ImportPlan(answer.Body) : null;
        if (plan is null) Result = Texts.ImportPrefs_None;
        return plan;
    }

    /// <summary>The rows with their state here: a preference of the desktop is compared with the one of this device.</summary>
    internal IReadOnlyList<(ImportEntry Entry, string Status)> Rows(ImportPlan plan) => [.. plan.entries.Select(e => (e, Status(e)))];

    private string Status(ImportEntry e)
    {
        if (e.status != "client" || e.target == "ios_pref") return e.status;
        var now = Rust.SettingSpec(e.key) is null ? null : app.Prefs.State.StoredSetting(e.key);
        var text = now switch
        {
            SettingValue.Text t => t.value, SettingValue.Json j => j.value, SettingValue.Bool b => b.value ? "true" : "false",
            SettingValue.Int i => i.value.ToString(), SettingValue.Double d => d.value.ToString(System.Globalization.CultureInfo.InvariantCulture), _ => null,
        };
        return text == e.value ? "unchanged" : "apply";
    }

    public async Task ImportAsync()
    {
        var answer = await app.Core.PostAsync(Path, new { dry_run = false });
        var plan = answer.Ok ? Rust.ImportPlan(answer.Body) : null;
        Result = plan is null ? Texts.ImportPrefs_Failed : Texts.ImportPrefs_Done.Fill(("n", plan.applied), ("m", await SyncAsync()));
    }

    public async Task UndoAsync()
    {
        var answer = await app.Core.PostAsync(Path + "/undo");
        var count = answer.Ok ? Rust.ImportUndoCount(answer.Body) : null;
        Result = count is null ? Texts.ImportPrefs_UndoFailed : Texts.ImportPrefs_Undone.Fill(("n", count), ("m", await SyncAsync()));
    }

    /// <summary>
    /// Takes the preferences of the last import once, or gives back those before it. Also at each connection: the
    /// import may come from another device. The daemon has them under "mac", for the desktop apps.
    /// </summary>
    public async Task<uint> SyncAsync()
    {
        if (await app.Core.GetKvAsync(PrefsKey) is not { } payload) return 0;
        try { return Rust.ApplyImportedPrefs(app.Prefs.State, payload, "mac"); }
        catch (StateException e) { app.Log($"imported preferences not kept: {e.GetType().Name}"); return 0; }
    }
}
