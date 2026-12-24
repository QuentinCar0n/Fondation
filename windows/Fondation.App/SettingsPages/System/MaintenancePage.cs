using Fondation.App.Controls;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;

namespace Fondation.App.SettingsPages;

/// <summary>Settings > Storage and diagnostics (MaintenanceSettingsPage).</summary>
public sealed partial class MaintenancePage : UserControl
{
    public MaintenancePage(AppServices services)
    {
        IsTabStop = false;
        var rows = new Rows(services);
        Content = rows.Scoped(() =>
        {
            var resume = new ScopedValue(services, "continueAfterRestart", "true");
            _ = resume.LoadAsync();
            var from = new ContentPresenter();
            void Mark() => from.Content = new ProvenanceMark(services.Core.Shell?.EnvironmentName ?? Texts.Daemon_ThisPc, resume.IsSet ? resume.On ? Texts.Maint_On : Texts.Maint_Off : null, Texts.Maint_On);
            Mark();
            from.While(() => resume.Changed += Mark, () => resume.Changed -= Mark);
            return Kit.Column(0, rows.ScopeBar("maintenance"),
                new SettingsSection(Texts.Maint_Updates)
                {
                    rows.Switch(rows.Machine(resume).As(j => j == "true", on => on ? "true" : "false"), Texts.Maint_Resume, Texts.Maint_ResumeDetail, extra: from),
                },
                new SettingsSection(Texts.Maint_Background)
                {
                    new BackgroundRow(services),
                    rows.Switch(rows.Daemon("keep_awake_while_working", true), Texts.Maint_Awake, Texts.Maint_AwakeDetail),
                },
                new SettingsSection(Texts.Maint_Artifacts)
                {
                    WorktreesPage.DaysRow(rows.Int(StorageCleanup.BrowserKey), Texts.Maint_Browser, Texts.Maint_BrowserDetail, 30, Texts.Maint_Browser),
                    WorktreesPage.DaysRow(rows.Int(StorageCleanup.LogsKey), Texts.Maint_Logs, Texts.Maint_LogsDetail, 30, Texts.Maint_Logs),
                },
                new CleanupSection(services),
                new DaemonPieces(services),
                new SettingsSection(Texts.Diag_Title)
                {
                    new SettingsRow(Texts.Diag_Title, Texts.Diag_Detail, SoftButton.Action(Texts.Diag_View, () => Sheets.Show(services, close => new DiagnosticsSheet(services).Frame(close))).Id("fd.settings.diagnostics")),
                },
                new ImportSection(services));
        });
    }
}

/// <summary>When work that nobody asked for may run on this PC (BackgroundActivityRow).</summary>
public sealed partial class BackgroundRow : UserControl
{
    private readonly AppServices services;

    public BackgroundRow(AppServices services)
    {
        this.services = services;
        IsTabStop = false;
        new Rows(services).OnPref(this, k => BackgroundActivity.Keys.Contains(k), Draw);
        Draw();
    }

    private static string NameOf(string policy) => policy switch { "performance" => Texts.Maint_Performance, "battery-saver" => Texts.Maint_Saver, _ => Texts.Maint_Balanced };

    private void Draw()
    {
        var prefs = services.Prefs;
        var profile = BackgroundActivity.Profile(prefs);
        var detail = profile switch
        {
            "performance" => Texts.Maint_PerformanceDetail, "battery-saver" => Texts.Maint_SaverDetail,
            "advanced" => Texts.Maint_AdvancedDetail.Fill(("name", NameOf(BackgroundActivity.Policy(prefs)))), _ => Texts.Maint_BalancedDetail,
        };
        var info = SoftButton.OfIcon(AppIcon.Info, Texts.Maint_PolicyInfo, null, 18, 12, "SettingsMuted");
        info.Click += (_, _) => new Flyout { Placement = FlyoutPlacementMode.Bottom, Content = Kit.Text(Texts.Maint_PolicyInfoText, 12, "SettingsStrong", wrap: true).With(t => t.Width = 276) }.ShowAt(info);
        var reset = SoftButton.OfIcon(AppIcon.Reset, Texts.Maint_BackgroundReset, () => BackgroundActivity.Reset(prefs), 18, 12, "SettingsMuted").Shown(BackgroundActivity.IsChanged(prefs));
        Content = new SettingsRow(Texts.Maint_Background, detail, Kit.Row(8,
            profile != "advanced" ? null : SoftButton.OfIcon(AppIcon.Settings, Texts.Maint_ConfigureTip, Tune, rest: "SettingsMuted").Named(Texts.Maint_Configure, "fd.settings.background.tune"),
            Rows.Wide(Fields.Picker(profile, [new("balanced", Texts.Maint_Balanced), new("performance", Texts.Maint_Performance), new("battery-saver", Texts.Maint_Saver),
                new("advanced", services.Scope.IsAll ? Texts.Maint_Advanced : Texts.Maint_AdvancedOne)], v => { prefs.Set(BackgroundActivity.ProfileKey, v); if (v == "advanced") Tune(); }, Texts.Maint_BackgroundName), 160)), extra: Kit.Row(2, info, reset));
    }

    private void Tune() => Sheets.Show(services, close =>
    {
        var rows = new Rows(services);
        var list = new ContentPresenter { HorizontalContentAlignment = HorizontalAlignment.Stretch };
        void Fill()
        {
            SettingsRow Number(string key, string title, string detail, int least, int most, int step, string label) =>
                new SettingsRow(title, detail, Rows.Live(rows.Int(key), (v, set) => Fields.Stepper(v, least, most, set, label, Texts.Maint_Seconds, step))).Pad(-12, 0, -12, 0);
            list.Content = Kit.Column(4,
                rows.Pick(rows.Text(BackgroundActivity.PolicyKey), Texts.Maint_Policy, Texts.Maint_PolicyDetail, [new("balanced", Texts.Maint_Balanced), new("performance", Texts.Maint_Performance), new("battery-saver", Texts.Maint_Saver)], Texts.Maint_PolicyName, width: 160, segmented: false).Pad(-12, 0, -12, 0),
                Number(BackgroundActivity.HealthKey, Texts.Maint_Health, Texts.Maint_HealthDetail, 30, 3600, 30, Texts.Maint_HealthName),
                Number(BackgroundActivity.ActiveKey, Texts.Maint_Active, Texts.Maint_ActiveDetail, 5, 600, 5, Texts.Maint_ActiveName),
                Number(BackgroundActivity.IdleKey, Texts.Maint_Idle, Texts.Maint_IdleDetail, 5, 3600, 15, Texts.Maint_IdleName));
        }
        Fill();
        return Sheets.Frame(560, Texts.Maint_SheetTitle, Texts.Maint_SheetDetail, list, SoftButton.Action(Texts.Maint_ResetAll, () => { BackgroundActivity.ResetTuning(services.Prefs); Fill(); }), SoftButton.Action(Texts.About_Done, close, prominent: true).Id("fd.settings.sheet.done"));
    });
}

/// <summary>"Delete now", and what the last run did.</summary>
public sealed partial class CleanupSection : UserControl
{
    public CleanupSection(AppServices services)
    {
        IsTabStop = false;
        var model = new StorageCleanup(services);
        void Draw()
        {
            var (browser, logs) = (model.BrowserDays, model.LogDays);
            var off = browser == 0 && logs == 0;
            // The sentence names only the rules that are on.
            var question = (browser > 0 && logs > 0 ? Texts.Maint_DeleteBoth.Fill(("artifacts", browser), ("logs", logs)) : browser > 0 ? Texts.Maint_DeleteBrowser.Fill(("artifacts", browser)) : Texts.Maint_DeleteLogs.Fill(("logs", logs)));
            var run = SoftButton.Action(Texts.Maint_DeleteNow, destructive: true).Confirm(Texts.Maint_DeleteTitle, question, () => _ = model.RunAsync(), Texts.Maint_Delete, true).Id("fd.settings.cleanup");
            run.IsEnabled = !off && !model.Running;
            var section = new SettingsSection(Texts.Maint_Cleanup) { new SettingsRow(Texts.Maint_DeleteNow, off ? Texts.Maint_NoRule : model.LastText(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()) ?? Texts.Maint_NeverRun, run) };
            if (model.Last is { } last)
            {
                SettingsRow Part(string title, CleanupPart p) => new(title, Texts.Maint_PartLine.Fill(("removed", p.Removed), ("kept", p.Kept), ("failed", p.Failed), ("size", Composer.FileSize.Of(p.Bytes))));
                section.Add(new SettingsStackRow(Texts.Maint_Last, services.Prefs.Text(StorageCleanup.LastKey), Kit.Column(0, Part(Texts.Maint_LogsPart, last.Logs), Part(Texts.Maint_BrowserPart, last.Browser)), collapsible: true, insetContent: false));
            }
            Content = section;
        }
        model.Changed += Draw;
        new Rows(services).OnPref(this, k => k is StorageCleanup.BrowserKey or StorageCleanup.LogsKey, Draw);
        Draw();
    }
}
