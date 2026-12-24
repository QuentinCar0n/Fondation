using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.SettingsPages;

/// <summary>"Import settings from another app", at the end of Storage and diagnostics (SettingsImportSection.swift).</summary>
public sealed partial class ImportSection : UserControl
{
    private readonly AppServices services;
    private readonly SettingsImport model;
    private bool loading;

    public ImportSection(AppServices services)
    {
        this.services = services;
        model = new SettingsImport(services);
        IsTabStop = false;
        Draw();
    }

    private void Draw()
    {
        var preview = SoftButton.Action(loading ? Texts.ImportPrefs_Loading : Texts.ImportPrefs_Preview, () => _ = PreviewAsync()).Id("fd.settings.import.preview");
        preview.IsEnabled = !loading;
        var section = new SettingsSection(Texts.ImportPrefs_Title)
        {
            new SettingsRow(Texts.ImportPrefs_Row, Texts.ImportPrefs_Detail, Kit.Row(8,
                SoftButton.Action(Texts.ImportPrefs_Undo).Confirm(Texts.ImportPrefs_UndoTitle, Texts.ImportPrefs_UndoMessage, () => _ = Do(model.UndoAsync), Texts.ImportPrefs_UndoConfirm), preview)),
        };
        if (model.Result.Length > 0) section.Add(new SettingsStackRow(Texts.ImportPrefs_Last, model.Result, Kit.Text(Texts.ImportPrefs_LastDetail, 12, "SettingsMuted", wrap: true), collapsible: true).With(r => Microsoft.UI.Xaml.Automation.AutomationProperties.SetLiveSetting(r, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite)));
        Content = section;
    }

    private async Task Do(Func<Task> run)
    {
        await run();
        await services.Providers.LoadAsync();
        Draw();
    }

    private async Task PreviewAsync()
    {
        loading = true;
        Draw();
        var plan = await model.PreviewAsync();
        loading = false;
        Draw();
        if (plan is not null) Sheets.Show(services, close => Preview(plan, close));
    }

    private FrameworkElement Preview(ImportPlan plan, Action close)
    {
        var rows = model.Rows(plan);
        var table = new StackPanel();
        Grid Line(double height, params UIElement[] cells) =>
            Kit.Line(10, ("90", cells[0]), ("2*", cells[1]), ("1*", cells[2]), ("2*", cells[3]), ("1*", cells[4])).With(g => { g.MinHeight = height; g.Padding = new Thickness(10, 0, 10, 0); });
        TextBlock Cell(string text, string brush = "SettingsStrong", string tip = "") => Kit.Text(text, 12, brush).Tip(tip);
        void Fill(bool every)
        {
            table.Children.Clear();
            foreach (var (e, status) in rows.Where(r => every || r.Status is "apply" or "client" or "delegated"))
            {
                if (table.Children.Count > 0) table.Children.Add(Kit.Rule("SettingsRowDivider"));
                var (name, brush) = status switch
                {
                    "apply" => (Texts.ImportPrefs_Change, "SettingsSwitchOn"), "unchanged" => (Texts.ImportPrefs_Same, "SettingsMuted"), "client" => (Texts.ImportPrefs_Phone, "SettingsStrong"),
                    "delegated" => (Texts.ImportPrefs_Recorded, "SettingsStrong"), "skipped" => (Texts.ImportPrefs_Kept, "SettingsStrong"), "ui_state" => (Texts.ImportPrefs_UiState, "SettingsMuted"),
                    _ => (Texts.ImportPrefs_Unsupported, "SettingsStrong"),
                };
                table.Children.Add(Line(28, Cell(name, brush), Cell(e.sourceKey, tip: e.source), Cell(e.sourceValue, tip: e.sourceValue), Cell(e.key.Length == 0 ? "-" : e.key, tip: e.note), Cell(e.value, tip: e.value)));
            }
        }
        Fill(false);
        var all = new CheckBox { Content = Kit.Text(Texts.ImportPrefs_Every, 12.5, "SettingsStrong") };
        all.Click += (_, _) => Fill(all.IsChecked == true);
        SoftButton? import = null;
        import = SoftButton.Action(Texts.ImportPrefs_Import, async () =>
        {
            import!.IsEnabled = false;
            import.Content = Kit.Text(Texts.ImportPrefs_Importing, 13, "OnAccent", FontWeights.Medium);
            await Do(model.ImportAsync);
            close();
        }, prominent: true).Id("fd.settings.import.go");
        TextBlock Head(string text) => Kit.Text(text, 12, "SettingsMuted", FontWeights.Medium);
        var box = Kit.Box(Kit.Stack(0, ("Auto", Line(30, Head(Texts.ImportPrefs_Status), Head(Texts.ImportPrefs_Setting), Head(Texts.ImportPrefs_Value), Head("Fondation"), Head(Texts.ImportPrefs_New))),
            ("Auto", Kit.Rule("SettingsHairline")), ("*", new ScrollViewer { Content = table, HorizontalScrollMode = ScrollMode.Disabled })), "SettingsFill", "SettingsHairline", 8).With(b => { b.MinHeight = 320; b.MaxHeight = 380; });
        return Sheets.Frame(900, Texts.ImportPrefs_Row, Texts.ImportPrefs_Changes.Fill(("n", rows.Count(r => r.Status == "apply")), ("source", plan.sourceDir)),
            Kit.Column(10, all, box, Kit.Text(Texts.ImportPrefs_Foot, 12, "SettingsMuted")), SoftButton.Action(Texts.Setting_Cancel, close), import);
    }
}
