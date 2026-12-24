using System.Text.Json.Nodes;
using Fondation.App.Commands;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Settings;

/// <summary>"Restore device defaults" (SettingsRootView): what a page changed on this device, and the way back.</summary>
public sealed class DeviceDefaults(AppModel app)
{
    /// <summary>The settings of each group that are kept on this device; one that ends with a star is a beginning.</summary>
    private static readonly Dictionary<string, string[]> Keys = new()
    {
        ["general"] = ["pref.nav.prs", "pref.nav.issues", "pref.labs.boringSidebar", "pref.projectOrder", "pref.workingSection", "pref.confirmUnpin", "pref.confirmArchive", "pref.confirmDelete",
            "pref.confirmTerminalClose", QuitGuard.Key, "pref.language", "pref.timeFormat"],
        ["appearance"] = ["pref.appearance.*"], ["chat"] = ["pref.chat.*"], ["diffs"] = ["pref.diff.*", "pref.pr.*"], ["keybindings"] = [KeyMap.Key], ["voice"] = ["pref.voice.*"],
        ["snap-shot"] = ["pref.snapshots.*"], ["providers"] = ["pref.providers.healthIntervalSecs", "pref.providers.compactIdle"], ["threads"] = ["pref.threads.*"], ["browser"] = ["pref.browser.*"],
        ["devices"] = ["pref.devices.*"], ["source-control"] = ["pref.sc.*"], ["worktrees"] = ["pref.wt.*"], ["access"] = ["pref.sharing.*"],
        ["maintenance"] = ["pref.maint.providerUpdateChecks", "pref.maint.continueAfterRestart", "pref.maint.backgroundProfile", "pref.maint.backgroundPolicy", "pref.maint.hostPowerActiveSecs",
            "pref.maint.hostPowerIdleSecs", "pref.maint.deleteBrowserArtifactsDays", "pref.maint.deleteLogsDays"],
        ["labs"] = ["pref.labs.*"], ["notifications"] = ["pref.threadNotifications", "pref.inAppNotifications", "pref.notify.*"],
    };

    private static readonly string[] All = [.. Rust.SettingsRegistry().Where(s => !s.isPrefix && s.key.StartsWith("pref.", StringComparison.Ordinal)).Select(s => s.key)];

    /// <summary>The settings of the daemon as a new one has them.</summary>
    public static JsonObject Machine => new()
    {
        ["keep_awake_while_working"] = true, ["stream_reasoning"] = true, ["auto_capture_checkpoints"] = true, ["require_device_approval"] = false, ["worktree_cleanup_after_days"] = 14,
        ["preferred_editor"] = "cursor", ["max_runtime_mode_ceiling"] = null, ["theme"] = "system", ["translucent_sidebar"] = true, ["default_provider_instance_id"] = "claude-default",
        ["default_runtime_mode"] = "auto",
    };

    /// <summary>One of these groups has a value of its own on this device.</summary>
    public bool Changed(IEnumerable<SettingsGroup> groups) => groups.SelectMany(g => Keys.GetValueOrDefault(g.Slug) ?? [])
        .SelectMany(k => k.EndsWith('*') ? All.Where(a => a.StartsWith(k[..^1], StringComparison.Ordinal)) : [k])
        .Any(k => app.Prefs.State.StoredSetting(k) is not null);

    public string Message()
    {
        var labels = new List<string>();
        if (Rust.IsThemeMixed(app.Prefs.State)) labels.Add(Texts.Settings_ThemeMix);
        if (app.Prefs.Text("pref.threads.defaultWorkspace") is not ("" or "local")) labels.Add(Texts.Settings_ThreadMode);
        return Texts.Settings_RestoreMessage + (labels.Count == 0 ? "" : Texts.Settings_RestoreChanged.Fill(("labels", string.Join(", ", labels))));
    }

    public async Task RestoreAsync(bool machineToo)
    {
        app.Prefs.ResetAll();
        if (new[] { "pref.appearance.theme", "pref.appearance.themeLight", "pref.appearance.themeDark" }.Any(k => app.Prefs.State.StoredSetting(k) is not null))
        {
            app.Toasts.Show(ToastKind.Error, Texts.Settings_RestoreFailed, Texts.Settings_TryAgain);
        }
        app.Keys.Forget();
        app.Scope.Set("");
        await app.Data.RemoveAsync(KeyMap.RemoteKey);
        if (!machineToo) return;
        // In one call: the daemon keeps the fields it is not given.
        await app.Core.RequestAsync("PUT", "/api/settings", Machine.ToJsonString());
        await app.Daemon.LoadAsync();
    }
}
