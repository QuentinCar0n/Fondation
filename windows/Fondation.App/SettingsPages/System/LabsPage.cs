using System.Text.Json;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.SettingsPages;

/// <summary>Settings > Labs (LabsSettingsPage). The rows the Mac hides because nothing reads them are not here.</summary>
public sealed partial class LabsPage : UserControl
{
    private const string Folders = "pref.labs.boringSidebar", Guests = "pref.labs.guestLinks", Workflows = "pref.labs.workflows";

    public LabsPage(AppServices services)
    {
        IsTabStop = false;
        var rows = new Rows(services);
        Content = rows.Scoped(() =>
        {
            var (folders, workflows) = (rows.Bool(Folders), rows.Bool(Workflows));
            var twoLines = rows.Switch("pref.labs.boringSidebarMultilineRows", Texts.Labs_TwoLines, Texts.Labs_TwoLinesDetail);
            var skipped = Skipped(services, rows);
            // What does not belong to one project stays as it is while one is chosen.
            twoLines.IsEnabled = skipped.IsEnabled = services.Scope.IsAll;
            return Kit.Column(0, rows.ScopeBar("labs"), new SettingsSection(Texts.Labs_Beta)
            {
                rows.Switch(folders, Texts.Labs_Folders, Texts.Labs_FoldersDetail),
                Rows.When(twoLines, folders, folders.Get),
                rows.Switch(GuestLinks(services, rows), Texts.Labs_Guests, Texts.Labs_GuestsDetail),
                rows.Switch(workflows, Texts.Labs_Workflows, Texts.Labs_WorkflowsDetail),
                Rows.When(skipped, workflows, workflows.Get),
                rows.Switch("pref.chat.suggestNextPrompt", Texts.Labs_Suggest, Texts.Labs_SuggestDetail),
                rows.Switch("pref.labs.simlock", Texts.Labs_Simlock, Texts.Labs_SimlockDetail),
            });
        });
    }

    /// <summary>The daemon decides: the switch shows what it answers.</summary>
    private static Source<bool> GuestLinks(AppServices services, Rows rows)
    {
        const string Path = "/api/guest-shares/settings";
        var kept = rows.Bool(Guests);
        static bool? On(CoreAnswer a) => a.Json is { ValueKind: JsonValueKind.Object } j && j.TryGetProperty("enabled", out var v) && v.ValueKind is JsonValueKind.True or JsonValueKind.False ? j.GetProperty("enabled").GetBoolean() : null;
        async Task Read() { if (On(await services.Core.GetAsync(Path)) is { } on && on != kept.Get()) kept.Set(on); }
        async Task Ask(bool on)
        {
            kept.Set(on);
            var answer = await services.Core.PostAsync(Path, new { enabled = on });
            if (On(answer) is { } now) { kept.Set(now); return; }
            kept.Set(!on);
            services.Toasts.Show(ToastKind.Error, on ? Texts.Labs_GuestsNotOn : Texts.Labs_GuestsNotOff, answer.Failure);
        }
        _ = Read();
        return kept with { Set = on => _ = Ask(on) };
    }

    private static SettingsRow Skipped(AppServices services, Rows rows)
    {
        const string Key = "workflowSkippedRunsKept";
        const int Usual = 500;
        int? kept = Parse(services.Data.Cached(Key));
        Action? changed = null;
        void Take(int? n) { kept = n; changed?.Invoke(); }
        var number = new Source<int>(() => kept ?? Usual, n => { Take(n); _ = services.Data.WriteAsync(Key, n.ToString()); }, (e, act) => e.While(() => changed += act, () => changed -= act),
            () => (kept ?? Usual) != Usual, () => { Take(null); _ = services.Data.RemoveAsync(Key); });
        async Task Load() { if (await services.Data.ReadAsync(Key) is { Answered: true } read) Take(Parse(read.Json)); }
        _ = Load();
        return rows.Row(number, Texts.Labs_Skipped, Texts.Labs_SkippedDetail, Rows.Live(number, (v, set) => Fields.Stepper(v, 0, 5000, set, Texts.Labs_Skipped, step: 50)), Texts.Labs_SkippedReset);
        static int? Parse(string? json) => int.TryParse(json, out var n) ? n : null;
    }
}
