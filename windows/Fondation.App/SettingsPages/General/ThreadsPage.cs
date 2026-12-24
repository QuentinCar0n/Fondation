using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.SettingsPages;

/// <summary>Settings > Threads (ThreadsSettingsPage). The simple interface has the model and the permissions of a new chat.</summary>
public sealed partial class ThreadsPage : UserControl
{
    private const string Model = "pref.threads.defaultModel", Effort = "pref.threads.defaultEffort", Fallback = "pref.threads.fallbackModel";
    private readonly AppServices services;
    private readonly Rows rows;

    internal static readonly IReadOnlyList<PickerOption> Modes =
    [
        new("supervised", Texts.Defaults_Supervised, Texts.Defaults_SupervisedDetail, AppIcon.Shield), new("auto_accept_edits", Texts.Defaults_Edits, Texts.Defaults_EditsDetail, AppIcon.Edit),
        new("auto", Texts.Defaults_Auto, Texts.Defaults_AutoDetail, AppIcon.ShieldCheck), new("full_access", Texts.Defaults_Full, Texts.Defaults_FullDetail, AppIcon.ShieldOff),
    ];

    public ThreadsPage(AppServices services)
    {
        this.services = services;
        rows = new Rows(services);
        IsTabStop = false;
        Content = rows.Scoped(Make);
    }

    private FrameworkElement Make() => Kit.Column(0, rows.ScopeBar("threads"), rows.DeviceNote(),
        rows.Advanced ? NewProjects() : null, NewThreads(),
        rows.Advanced ? new SettingsSection(Texts.Defaults_Snooze) { new SnoozeEditor(services) } : null,
        rows.Advanced ? Settle() : null, rows.Advanced ? TextGeneration() : null);

    private SettingsSection NewProjects()
    {
        var folder = rows.Text("pref.threads.addProjectBaseDir");
        var section = new SettingsSection(Texts.Defaults_NewProjects)
        {
            new SettingsRow(Texts.Defaults_Folder, Texts.Defaults_FolderDetail, Rows.Live(folder, (v, set) => FolderField(services, v, "~/", set, Texts.Defaults_FolderName, 286))),
            rows.Switch("pref.threads.cloneIntoHostFolders", Texts.Defaults_HostFolders, Texts.Defaults_HostFoldersDetail),
        };
        // What a new project starts with does not belong to one project.
        section.IsEnabled = services.Scope.IsAll;
        return section;
    }

    /// <summary>A folder, typed or chosen; under the folder of the user it is written with ~.</summary>
    internal static FrameworkElement FolderField(AppServices services, string value, string placeholder, Action<string> set, string label, double width, UIElement? trailing = null)
    {
        var box = Fields.Text(value, placeholder, width, label: label).Commit(set);
        async Task Choose()
        {
            if (await services.PickFolderAsync() is not { } path) return;
            box.Text = HomeFolder.Short(path);
            set(box.Text);
        }
        return Kit.Row(6, trailing, box, SoftButton.OfIcon(AppIcon.Folder, Texts.Defaults_ChooseFolder, () => _ = Choose()));
    }

    private SettingsSection NewThreads()
    {
        var model = rows.Text(Model);
        var provider = rows.Daemon("default_provider_instance_id", "claude-default");
        var both = new Source<string>(() => model.Get().Length == 0 ? provider.Get() : $"{provider.Get()}/{model.Get()}", v =>
        {
            var cut = v.IndexOf('/');
            provider.Set(cut < 0 ? v : v[..cut]);
            model.Set(cut < 0 ? "" : v[(cut + 1)..]);
        }, (e, act) => { model.Follow(e, act); provider.Follow(e, act); }, () => model.Get().Length > 0, () => model.Set(""));
        var title = rows.Advanced ? Texts.Defaults_Model : Texts.Defaults_DefaultModel;
        var effort = Rows.Live(rows.Text(Effort), (v, set) => Fields.Picker(v,
            [new("low", Texts.Defaults_Low, Icon: AppIcon.Limit), new("medium", Texts.Defaults_Medium, Icon: AppIcon.Limit), new("high", Texts.Defaults_High, Icon: AppIcon.Limit), new("max", Texts.Defaults_Max, Icon: AppIcon.Limit)], set, Texts.Defaults_Effort));
        var row = rows.Row(both, title, "", Kit.Row(6, ModelMenu.Make(services, both, title), effort), Texts.Defaults_ModelReset);
        void Say() => row.Detail = model.Get().Length == 0 ? Texts.Defaults_ModelAuto : Texts.Defaults_ModelDetail;
        Say();
        model.Follow(row, Say);

        var fallback = rows.Text(Fallback);
        var kept = fallback with { Set = v => { fallback.Set(v); _ = SaveFallback(v); } };
        var mode = rows.Daemon("default_runtime_mode", "auto");
        return new SettingsSection(rows.Advanced ? Texts.Defaults_NewThreads : Texts.Defaults_NewChats)
        {
            row,
            new SettingsRow(Texts.Defaults_Fallback, Texts.Defaults_FallbackDetail, ModelMenu.Make(services, kept, Texts.Defaults_Fallback, [("", Texts.Defaults_None)])).Shown(rows.Advanced),
            rows.Pick(mode, Texts.Defaults_Permissions, Texts.Defaults_PermissionsDetail, Modes, Texts.Defaults_PermissionsName, Texts.Defaults_PermissionsReset, 160),
            rows.Pick("pref.threads.defaultWorkspace", Texts.Defaults_Workspace, Texts.Defaults_WorkspaceDetail,
                [new("local", Texts.Defaults_Checkout), new("worktree", Texts.Defaults_Worktree)], Texts.Defaults_WorkspaceName, width: 160).Shown(rows.Advanced),
        };
    }

    /// <summary>The daemon reads it when a provider is out of usage. A refusal is told.</summary>
    private async Task SaveFallback(string value)
    {
        var status = await services.Core.PutKvAsync("settings.fallbackModel", System.Text.Json.JsonSerializer.Serialize(value));
        if (status is >= 200 and < 300) return;
        services.Toasts.Show(ToastKind.Error, Texts.Defaults_FallbackFailed, status == 0 ? Texts.Save_Unreachable : Texts.Save_Refused.Fill(("status", status)));
    }

    private SettingsSection Settle()
    {
        ScopedValue Value(string name, string usual) => new ScopedValue(services, name, usual).With(v => _ = v.LoadAsync());
        ScopedValue merged = Value("autoSettleMerged", "true"), days = Value("autoSettleAfterDays", "\"7\""), keep = Value("autoSettleKeepPullRequests", "false");
        Source<bool> Flag(ScopedValue v) => rows.Machine(v).As(j => j == "true", on => on ? "true" : "false");
        var number = rows.Machine(days).As(AutoSettle.Days, AutoSettle.Json);
        var on = number.As(d => d is not null, v => v ? AutoSettle.UsualDays : (int?)null) with
        {
            Changed = () => services.Scope.IsAll && AutoSettle.Days(days.Json) != AutoSettle.UsualDays, Reset = () => number.Set(AutoSettle.UsualDays),
        };
        var limits = Rust.CoordinatorLimits();
        SettingsRow Limit(string field, uint usual, string title, string detail) =>
            new(title, detail, Rows.Live(rows.Daemon(field, (int)usual), (v, set) => Fields.Stepper(v, (int)limits.min, (int)limits.max, set, title)));
        return new SettingsSection(Texts.Defaults_Settle)
        {
            rows.Switch(Flag(merged), Texts.Defaults_Merged, Texts.Defaults_MergedDetail, extra: new InheritanceMark(services, merged)),
            rows.Switch(on, Texts.Defaults_Inactive, Texts.Defaults_InactiveDetail, reset: Texts.Defaults_SettleReset, extra: new InheritanceMark(services, days)),
            Rows.When(new SettingsRow(Texts.Defaults_DaysTitle, Texts.Defaults_DaysDetail,
                Rows.Live(number, (v, set) => Fields.Stepper(v ?? AutoSettle.UsualDays, 1, AutoSettle.MostDays, n => set(n), Texts.Defaults_DaysName))), number, () => number.Get() is not null),
            rows.Switch(Flag(keep), Texts.Defaults_KeepPr, Texts.Defaults_KeepPrDetail, extra: new InheritanceMark(services, keep)),
            SettingsStackRow.Advanced(
                rows.Switch(rows.Daemon("stream_reasoning", true), Texts.Defaults_Reasoning, Texts.Defaults_ReasoningDetail),
                rows.Switch(rows.Daemon("auto_capture_checkpoints", true), Texts.Defaults_Checkpoints, Texts.Defaults_CheckpointsDetail),
                rows.Pick(rows.Daemon(() => services.Daemon.Text("max_runtime_mode_ceiling", ""), v => services.Daemon.SetAsync("max_runtime_mode_ceiling", v.Length == 0 ? null : v), ""),
                    Texts.Defaults_Ceiling, Texts.Defaults_CeilingDetail, [new("", Texts.Defaults_NoCeiling), .. Modes.Select(m => m with { Detail = "", Icon = AppIcon.None })], width: 200),
                Limit("coordinator_max_children", limits.defaultChildren, Texts.Defaults_Subagents, Texts.Defaults_SubagentsDetail),
                Limit("max_turns_per_account", limits.defaultTurnsPerAccount, Texts.Defaults_Turns, Texts.Defaults_TurnsDetail)),
        };
    }

    private SettingsSection TextGeneration()
    {
        var title = new TitleModel(services);
        void Follow(FrameworkElement e, Action act) => e.While(() => title.Changed += act, () => title.Changed -= act);
        var choice = new Source<string>(() => title.Selection, v => _ = title.SelectAsync(v), Follow);
        var words = new Source<string>(() => title.Instructions, v => _ = title.InstructAsync(v), Follow, () => title.Instructions.Length > 0, () => _ = title.InstructAsync(""));
        _ = title.LoadAsync();

        var reset = SoftButton.OfIcon(AppIcon.Reset, Texts.Defaults_TitlesReset, words.Reset, 18, 12, "SettingsMuted").Shown(words.Changed!());
        words.Follow(reset, () => reset.Shown(words.Changed!()));
        var streaming = rows.Text("pref.threads.responseStreaming");
        var row = rows.Pick(streaming, Texts.Defaults_Streaming, " ", [new("live", Texts.Defaults_Live), new("paragraph", Texts.Defaults_Paragraph), new("turn", Texts.Defaults_Turn)], width: 224);
        void Say() => row.Detail = streaming.Get() switch { "paragraph" => Texts.Defaults_ParagraphDetail, "turn" => Texts.Defaults_TurnDetail, _ => Texts.Defaults_LiveDetail };
        Say();
        streaming.Follow(row, Say);
        return new SettingsSection(Texts.Defaults_Text)
        {
            new SettingsRow(Texts.Defaults_TextModel, Texts.Defaults_TextModelDetail, ModelMenu.Make(services, choice, Texts.Defaults_TextModel,
                [("", Texts.Defaults_SameAsThread), ("off", Texts.Defaults_Off)], p => p.driverKind is "claude" or "codex")),
            SettingsStackRow.Advanced(
                new SettingsStackRow(Texts.Defaults_Titles, Texts.Defaults_TitlesDetail,
                    Rows.Live(words, (v, set) => Fields.Area(v, Texts.Defaults_TitlesExample, 80, Texts.Defaults_Titles).Commit(set, autosave: true)), reset),
                row),
        };
    }
}

/// <summary>Paths under the folder of the user, with ~.</summary>
public static class HomeFolder
{
    public static string Short(string path)
    {
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        return path.StartsWith(home, StringComparison.OrdinalIgnoreCase) && (path.Length == home.Length || path[home.Length] is '\\' or '/') ? "~" + path[home.Length..] : path;
    }
}

/// <summary>The choices of the snooze menus, one on each line (Settings > Threads > Snooze).</summary>
public sealed partial class SnoozeEditor : UserControl
{
    private readonly SnoozeOptions options;
    private readonly AppServices services;
    private readonly StackPanel list = new() { Spacing = 6 };

    public SnoozeEditor(AppServices services)
    {
        this.services = services;
        options = new SnoozeOptions(services.Prefs);
        IsTabStop = false;
        var rows = new Rows(services);
        var reset = SoftButton.OfIcon(AppIcon.Reset, Texts.Defaults_SnoozeReset, options.Reset, 18, 12, "SettingsMuted");
        var now = Kit.Text("", 12, "SettingsMuted", wrap: true).Id("fd.settings.snooze.now");
        var full = Kit.Text(Texts.Defaults_SnoozeFull, 12, "SettingsMuted");
        var add = SoftButton.Action(Texts.Defaults_SnoozeAdd, options.Add, icon: AppIcon.Add).Id("fd.settings.snooze.add");
        Content = Kit.Column(12,
            Kit.Column(4, Kit.Row(6, SettingsSearch.Title(Texts.Defaults_SnoozeOptions), reset), Kit.Text(Texts.Defaults_SnoozeDetail, 12, "SettingsMuted", wrap: true)),
            list, Kit.Line(8, ("*", now), ("Auto", full), ("Auto", add))).Pad(12, 12, 12, 12);
        this.Id(SettingsSearch.Anchor(Texts.Defaults_SnoozeOptions));
        void Draw()
        {
            reset.Shown(options.Changed);
            now.Text = options.MenuNow(DateTime.Now);
            var count = options.List.Count;
            full.Shown(count >= SnoozeOptions.Most);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetHelpText(add, count >= SnoozeOptions.Most ? Texts.Defaults_SnoozeFull : "");
            list.Children.Clear();
            for (var i = 0; i < count; i++) list.Children.Add(Row(i, options.List[i]));
        }
        rows.OnPref(this, k => k is SnoozeOptions.Key or "pref.timeFormat", Draw);
        Draw();
    }

    private Grid Row(int index, SnoozeOption o)
    {
        var when = Rows.Wide(Fields.Picker(o.When,
        [
            new("after", Texts.Defaults_In), new("today", Texts.Defaults_Today), new("tomorrow", Texts.Defaults_Tomorrow), new("monday", Texts.Defaults_Monday), new("tuesday", Texts.Defaults_Tuesday),
            new("wednesday", Texts.Defaults_Wednesday), new("thursday", Texts.Defaults_Thursday), new("friday", Texts.Defaults_Friday), new("saturday", Texts.Defaults_Saturday), new("sunday", Texts.Defaults_Sunday),
        ], v => options.Set(index, x => x with { When = v }), Texts.Defaults_When), 144).Id($"fd.settings.snooze.when.{index}");
        bool one = o.Amount == 1, day = o.When is "today" or "tomorrow";
        UIElement middle = o.When == "after"
            ? Kit.Row(9, Fields.Stepper(o.Amount, 1, 99, v => options.Set(index, x => x with { Amount = v }), Texts.Defaults_Amount),
                Rows.Wide(Fields.Picker(o.Unit, [new("minutes", one ? Texts.Defaults_Minute : Texts.Defaults_Minutes), new("hours", one ? Texts.Defaults_Hour : Texts.Defaults_Hours), new("days", one ? Texts.Defaults_Day : Texts.Defaults_Days)],
                    v => options.Set(index, x => x with { Unit = v }), Texts.Defaults_Unit, false), 144))
            : Kit.Row(8, day ? Kit.Text(Texts.Defaults_At, 12, "SettingsMuted") : null, Fields.Time(o.Minutes, m => options.Set(index, x => x.At(m)))).Pad(day ? 0 : 18, 0, 0, 0);
        var (title, time) = o.Preview(DateTime.Now, at => Chats.WallClock.Time(services.Prefs, at));
        return Kit.Line(9, ("Auto", when), ("*", middle), ("Auto", Kit.Row(4, Kit.Text(title, 12, "SettingsStrong"), Kit.Text(time, 12, "SettingsMuted"))),
            ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Defaults_SnoozeRemove.Fill(("n", index + 1)), () => options.RemoveAt(index), rest: "SettingsMuted")));
    }
}
