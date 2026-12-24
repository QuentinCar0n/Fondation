using System.Globalization;
using Fondation.App.Automations;
using Fondation.App.Controls;
using Fondation.App.SettingsPages;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using uniffi.fondation_client_core;

namespace Fondation.App.AutomationViews;

/// <summary>"New task" and "Edit task" (ScheduledTaskEditorSheet). The form is made again when a choice changes its fields, not while someone types.</summary>
internal sealed partial class ScheduleSheet : GroupView
{
    private readonly AppServices services;
    private readonly SchedulesModel list;
    private readonly ScheduleEditor editor;
    private readonly ScrollViewer scroll;
    private readonly ContentControl form = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
    private readonly ContentControl foot = new() { HorizontalContentAlignment = HorizontalAlignment.Right, HorizontalAlignment = HorizontalAlignment.Right, IsTabStop = false };
    private readonly Action close;
    private readonly DispatcherTimer watch = new() { Interval = TimeSpan.FromSeconds(5) };
    private bool connected;

    public ScheduleSheet(AppServices services, SchedulesModel list, ScheduleEditor editor, Action close)
    {
        (this.services, this.list, this.editor, this.close) = (services, list, editor, close);
        IsTabStop = false;
        (Width, MaxHeight, Margin) = (560, 680, new Thickness(16));
        scroll = new ScrollViewer { Content = form, HorizontalScrollMode = ScrollMode.Disabled, Padding = new Thickness(20) };
        var title = editor.Task is null ? Texts.Schedule_New : Texts.Schedule_Edit;
        Content = Kit.Box(Kit.Stack(0, ("Auto", Kit.Column(4, Kit.Text(title, 16, "SettingsStrong", FontWeights.SemiBold).Heading(1), Kit.Text(Texts.Schedule_Detail, 13, "SettingsMuted", wrap: true)).With(c => c.Padding = new Thickness(20))),
            ("Auto", Kit.Rule("SettingsRowDivider")), ("*", scroll), ("Auto", Kit.Rule("SettingsRowDivider")), ("Auto", foot.With(f => f.Margin = new Thickness(16)))), "SettingsWindow", "SettingsPanelBorder", 12);
        this.Named(title, "fd.schedule.sheet");
        void Look() => editor.Look(list.Failed ? null : list.All);
        // The task may be deleted elsewhere, and the machine may come back, while the form is open.
        watch.Tick += (_, _) => { if (connected != editor.Connected) Draw(); if (editor.Task is not null && editor.Connected && !editor.Saving) _ = list.LoadAsync(); };
        this.While(() => { editor.Changed += Draw; editor.Problem += Alert; list.Changed += Look; watch.Start(); _ = editor.LoadAsync(); }, () => { editor.Changed -= Draw; editor.Problem -= Alert; list.Changed -= Look; watch.Stop(); });
        Draw();
    }

    private async void Alert(ScheduleProblem p) =>
        await new ContentDialog { XamlRoot = XamlRoot, Title = p.title, Content = Kit.Text(p.detail, 14, "FgMuted", wrap: true), CloseButtonText = Texts.Schedule_Ok, DefaultButton = ContentDialogButton.Close, RequestedTheme = ActualTheme }.ShowAsync();

    private ScheduleDraft D { get => editor.Draft; set => editor.Draft = value; }
    private ScheduleOptions O { get => editor.Options; set => editor.Options = value; }

    private void Draw()
    {
        connected = editor.Connected;
        var focused = (Microsoft.UI.Xaml.Input.FocusManager.GetFocusedElement(XamlRoot ?? services.MainRoot()!) as FrameworkElement) is { } f && Inside(f) ? AutomationProperties.GetAutomationId(f) : "";
        var at = scroll.VerticalOffset;
        foot.Content = Kit.Row(8, SoftButton.Action(Texts.Schedule_Cancel, close).Id("fd.schedule.cancel"),
            SoftButton.Action(editor.Saving ? Texts.Schedule_Saving : editor.Task is null ? Texts.Schedule_Create : Texts.Schedule_Save, () => _ = SaveAsync(), prominent: true).With(b => { b.IsEnabled = editor.CanSave; b.Opacity = editor.CanSave ? 1 : 0.5; }).Id("fd.schedule.save"));
        if (!editor.Loaded) { form.Content = Pieces.Ring(16); return; }
        form.IsEnabled = !editor.Saving;
        form.Content = Form();
        form.UpdateLayout();
        scroll.ChangeView(null, at, null, true);
        if (focused.Length > 0 && Find(form, focused) is { } again) again.Focus(FocusState.Programmatic);
        else if (focused.Length == 0 && at == 0 && D.title.Length == 0) (Find(form, "fd.schedule.name"))?.Focus(FocusState.Programmatic);
    }

    private bool Inside(DependencyObject e)
    {
        for (var up = e; up is not null; up = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(up)) if (up == this) return true;
        return false;
    }

    private static Control? Find(DependencyObject root, string id)
    {
        for (var i = 0; i < Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChildrenCount(root); i++)
        {
            var c = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(root, i);
            if (c is Control k && AutomationProperties.GetAutomationId(k) == id) return k;
            if (Find(c, id) is { } found) return found;
        }
        return null;
    }

    private async Task SaveAsync() { if (await editor.SaveAsync()) close(); }

    // Fields

    private static StackPanel Field(string label, string hint, params UIElement?[] content) =>
        Kit.Column(6, [Kit.Row(6, Kit.Text(label, 13, "SettingsStrong", FontWeights.Medium), hint.Length == 0 ? null : Kit.Text(hint, 12, "SettingsMuted")), .. content]);

    private static TextBox Box(string value, string placeholder, double width, string label, string id, Action<string> set, bool mono = false) =>
        Fields.Text(value, placeholder, width, mono, label: label).With(b => { b.TextChanged += (_, _) => set(b.Text); if (!double.IsNaN(width)) b.HorizontalAlignment = HorizontalAlignment.Left; }).Id("fd.schedule." + id);

    private static FrameworkElement Pick(string value, IReadOnlyList<PickerOption> options, Action<string> set, string label, string id, double width = 320) =>
        Rows.Wide(Fields.Picker(value, options, set, label, false), width).With(p => p.HorizontalAlignment = HorizontalAlignment.Left).Id("fd.schedule." + id);

    private StackPanel Form()
    {
        var o = O;
        var project = editor.Projects.FirstOrDefault(p => p.Id == D.projectId);
        var column = Kit.Column(18);
        void Add(UIElement? e) { if (e is not null) column.Children.Add(e); }
        if (!editor.Connected) Add(Kit.Text(Texts.Schedule_Reconnect, 13, "ErrorText", wrap: true));
        if (editor.Missing) Add(Kit.Text(Texts.Schedule_Gone, 13, "ErrorText", wrap: true).Id("fd.schedule.gone"));
        Add(Field(Texts.Schedule_Name, "", Box(D.title, Texts.Schedule_NameExample, double.NaN, Texts.Schedule_Name, "name", v => D = D with { title = v })));
        Add(Field(Texts.Schedule_Project, "", Pick(D.projectId, editor.Projects.Count == 0 ? [new("", Texts.Schedule_NoProject)] : [.. editor.Projects.Select(p => new PickerOption(p.Id, p.Name))], editor.SetProject, Texts.Schedule_Project, "project")));
        Add(Destination());
        if (!o.toBot)
        {
            Add(Field(Texts.Schedule_Workspace, "", Pick(o.workspace, [new("worktree", Texts.Schedule_Worktree), new("root", Texts.Schedule_Root), new("existing_worktree", Texts.Schedule_Existing)],
                v => { O = O with { workspace = v }; editor.Redraw(); }, Texts.Schedule_Workspace, "workspace")));
            if (o.workspace == "worktree") Add(Field(Texts.Schedule_Branch, "", Box(o.baseBranch ?? "", project?.Full.defaultBranch is { Length: > 0 } b ? b : Texts.Schedule_BranchUsual, 320, Texts.Schedule_Branch, "branch", v => O = O with { baseBranch = v.Length == 0 ? null : v }, true)));
            if (o.workspace == "existing_worktree") Add(Field(Texts.Schedule_Path, "", Box(o.checkoutPath ?? "", Texts.Schedule_PathExample, double.NaN, Texts.Schedule_Path, "path", v => O = O with { checkoutPath = v }, true)));
        }
        Add(Field(Texts.Schedule_Prompt, "", Fields.Area(Shown(D.prompt), Texts.Schedule_PromptExample, 110, Texts.Schedule_Prompt).With(b => b.TextChanged += (_, _) => D = D with { prompt = Typed(b.Text) }).Id("fd.schedule.prompt")));
        if (!o.toBot)
        {
            var models = services.Providers.List;
            Add(Field(Texts.Schedule_Model, "", Pick(D.providerInstanceId, models.Count == 0 ? [new("", Texts.Schedule_NoModels)] : [.. models.Select(p => new PickerOption(p.instanceId, p.label))], v => D = D with { providerInstanceId = v }, Texts.Schedule_Model, "model")));
        }
        Add(When());
        if (o.mode != "webhook")
            Add(Field(Texts.Schedule_Gate, Texts.Schedule_Optional, Box(o.gateScript, Texts.Schedule_GateExample, double.NaN, Texts.Schedule_Gate, "gate", v => O = O with { gateScript = v }, true), Fields.Muted(Texts.Schedule_GateNote)));
        Add(Toggle(Texts.Schedule_Enabled, Texts.Schedule_EnabledNote, D.enabled, v => D = D with { enabled = v }, "enabled"));
        return column;
    }

    /// <summary>A field of several lines has its own line ends.</summary>
    private static string Shown(string text) => text.Replace("\n", "\r\n");
    private static string Typed(string text) => text.Replace("\r\n", "\n").Replace('\r', '\n');

    private static Grid Toggle(string title, string note, bool on, Action<bool> set, string id) => Kit.Line(12, ("*", Kit.Column(2, Kit.Text(title, 13, "SettingsStrong", FontWeights.Medium), Fields.Muted(note))), ("Auto", Fields.Switch(on, set, title).Id("fd.schedule." + id)));

    private StackPanel Destination()
    {
        var o = O;
        var pick = Pick(o.toBot ? "bot" : o.threadMode, [new("new_thread", Texts.Schedule_NewThread), new("continue", Texts.Schedule_Continue), new("fresh_session", Texts.Schedule_Fresh), new("bot", Texts.Schedule_Bot)], editor.SetDestination, Texts.Schedule_Destination, "destination");
        if (o.toBot)
        {
            IReadOnlyList<PickerOption> bots = editor.Bots is not { } list ? [new("", Texts.Schedule_BotsLoading)] : editor.BotsFailed ? [new("", Texts.Schedule_BotsFailed)] : list.Count == 0 ? [new("", Texts.Schedule_BotsNone)] : [.. list.Select(b => new PickerOption(b.Id, b.Name))];
            return Field(Texts.Schedule_Destination, "", pick, Pick(o.botId ?? "", bots, v => O = O with { botId = v }, Texts.Schedule_BotField, "bot"), Fields.Muted(Texts.Schedule_BotNote), o.mode == "webhook" ? Fields.Muted(Texts.Schedule_BotHook) : null);
        }
        var one = o.threadMode != "new_thread";
        return Field(Texts.Schedule_Destination, "", pick, one ? ThreadPicker() : null, Fields.Muted(Rust.ScheduleDestinationText(o)), one ? Fields.Muted(Texts.Schedule_ThreadDeletes) : null);
    }

    private SoftButton ThreadPicker()
    {
        var threads = services.Facts.Threads.Where(t => t.projectId == D.projectId).ToList();
        static string Title(ThreadView t) => t.title.Length == 0 ? Texts.Schedule_Untitled : t.title;
        var current = threads.FirstOrDefault(t => t.id == O.threadId);
        var words = current is null ? Texts.Schedule_FirstRun : Title(current);
        var button = (SoftButton)Rows.Wide(Fields.Dropdown(Kit.Row(6, Kit.Icon(AppIcon.Chat, 14, "SettingsNavMuted"), Kit.Text(words, 14, "SettingsStrong").With(t => t.MaxWidth = 240)), $"{Texts.Schedule_Thread}, {words}"), 320);
        button.HorizontalAlignment = HorizontalAlignment.Left;
        button.Id("fd.schedule.thread").Click += (_, _) =>
        {
            var flyout = new Flyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
            var rows = new StackPanel();
            var search = Fields.Text("", Texts.Schedule_SearchThreads, double.NaN, label: Texts.Schedule_SearchName).Id("fd.schedule.thread.search");
            void Fill()
            {
                rows.Children.Clear();
                foreach (var t in threads.Where(t => t.title.Contains(search.Text, StringComparison.CurrentCultureIgnoreCase)))
                    rows.Children.Add(SoftButton.OfRow(Kit.Text(Title(t), 13, "SettingsStrong"), () => { flyout.Hide(); O = O with { threadId = t.id }; editor.Redraw(); }).With(b => b.Padding = new Thickness(8, 0, 8, 0)).Named(Title(t), "fd.schedule.thread." + t.id));
                if (rows.Children.Count == 0) rows.Children.Add(Kit.Text(Texts.Schedule_NoThreads, 13, "SettingsMuted").Pad(6, 6, 6, 6));
            }
            search.TextChanged += (_, _) => Fill();
            Fill();
            flyout.Content = Kit.Column(6, search, new ScrollViewer { Content = rows, MaxHeight = 260 }).With(c => c.Width = 280);
            flyout.ShowAt(button);
        };
        return button;
    }

    private StackPanel When()
    {
        var o = O;
        var column = Kit.Column(12);
        if (editor.Task is { intervalSecs: > 0 and < 60 } && o.mode == "interval") column.Children.Add(Fields.Muted(Texts.Schedule_Legacy));
        column.Children.Add(Kit.Text(Texts.Schedule_Schedule, 13, "SettingsStrong", FontWeights.Medium));
        column.Children.Add(new Segmented([("fixed_time", Texts.Schedule_AtTime), ("once", Texts.Schedule_Once), ("interval", Texts.Schedule_Interval), ("webhook", Texts.Schedule_Webhook)], o.mode, editor.SetMode, Texts.Schedule_Type).Id("fd.schedule.mode"));
        column.Children.Add(o.mode switch { "webhook" => Webhook(), "once" => Once(), "fixed_time" => AtTime(), _ => Every() });
        return column;
    }

    private StackPanel Once()
    {
        var at = DateTimeOffset.FromUnixTimeMilliseconds(D.runAtMs).ToLocalTime();
        var day = new CalendarDatePicker { Date = at, MinDate = DateTimeOffset.Now.AddYears(-1) }.Named(Texts.Schedule_RunOn, "fd.schedule.day");
        var minutes = (int)at.TimeOfDay.TotalMinutes;
        void Set(DateTimeOffset date, int minute) => D = D with { runAtMs = Chats.WallClock.Ms(date.Date.AddMinutes(minute)) };
        day.DateChanged += (_, e) => { if (e.NewDate is { } d) Set(at = d, minutes); };
        return Kit.Row(8, Kit.Text(Texts.Schedule_RunOn, 13, "SettingsStrong"), day, Fields.Time(minutes, v => Set(at, minutes = v)));
    }

    private Panel AtTime()
    {
        var days = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 2 };
        var letters = Texts.Schedule_DayLetters.Split(' ');
        foreach (var d in new long[] { 1, 2, 3, 4, 5, 6, 0 })
        {
            var on = O.weekdays.Contains(d);
            var b = new SoftButton { Width = 28, Height = 26, CornerRadius = new CornerRadius(6), Content = Kit.Text(letters[d], 12, "SettingsStrong", FontWeights.Medium) }.Colors(null, "SettingsFillHover", "SettingsFieldBorder").Does(() => editor.ToggleDay(d));
            if (on) b.Background = Tokens.Brush("SettingsStrong", 0.12);
            days.Children.Add(b.Named(CultureInfo.InvariantCulture.DateTimeFormat.DayNames[d], "fd.schedule.day." + d).State(on ? "selected" : ""));
        }
        var row = new WrapRow(8);
        row.Children.Add(Kit.Text(Texts.Schedule_RunAt, 13, "SettingsStrong"));
        row.Children.Add(Fields.Time((int)D.timeMinutes, v => D = D with { timeMinutes = v }).Id("fd.schedule.time"));
        row.Children.Add(Kit.Text(Zone(), 12, "SettingsMuted"));
        row.Children.Add(Kit.Text(Texts.Schedule_On, 12, "SettingsMuted"));
        row.Children.Add(days.Named(Texts.Schedule_Days));
        return row;
    }

    /// <summary>Windows has no short names for its zones: the offset says it.</summary>
    private static string Zone()
    {
        var offset = DateTimeOffset.Now.Offset;
        return offset == TimeSpan.Zero ? "UTC" : $"UTC{(offset < TimeSpan.Zero ? "-" : "+")}{offset.Duration():h\\:mm}".Replace(":00", "");
    }

    private StackPanel Every()
    {
        var unit = Kit.Text("", 12, "SettingsMuted");
        void Say() => unit.Text = double.TryParse(D.intervalMinutes, NumberStyles.Float, CultureInfo.InvariantCulture, out var n) && n == 1 ? Texts.Schedule_Minute : Texts.Schedule_Minutes;
        Say();
        return Kit.Row(8, Kit.Text(Texts.Schedule_Every, 13, "SettingsStrong"), Box(D.intervalMinutes, "60", 80, Texts.Schedule_Every, "interval", v => { D = D with { intervalMinutes = v.Trim().Replace(',', '.') }; Say(); }), unit);
    }

    // Webhook

    private Grid Address(string text, string label, string id, SoftButton? more)
    {
        var copy = SoftButton.Action(Texts.Schedule_Copy).Id($"fd.schedule.{id}.copy");
        copy.Click += async (_, _) =>
        {
            if (!services.Copy(text, "")) return;
            void Say(string words) { ((TextBlock)((StackPanel)copy.Content).Children[0]).Text = words; copy.Named(words); }
            Say(Texts.Schedule_Copied);
            await Task.Delay(1500);
            Say(Texts.Schedule_Copy);
        };
        return Kit.Line(6, ("*", Fields.Text(text, "", double.NaN, true, label: label).With(b => { b.IsReadOnly = true; b.FontSize = 12; }).Id("fd.schedule." + id)), ("Auto", copy), ("Auto", more));
    }

    private StackPanel Webhook()
    {
        var o = O;
        var column = Kit.Column(14, new PolicyNote(services, "webhookTasks"));
        void Add(UIElement? e) { if (e is not null) column.Children.Add(e); }
        if (editor.Task is null) Add(Fields.Muted(Texts.Schedule_UrlLater));
        else
        {
            Add(Address(editor.HookUrl, Texts.Schedule_HookUrl, "url", SoftButton.Action(Texts.Schedule_Rotate).Confirm(Texts.Schedule_RotateTitle, "", () => _ = editor.RotateAsync(), Texts.Schedule_Rotate, true).Id("fd.schedule.rotate")));
            if (editor.Relay is { } relay)
            {
                Add(Address(relay.Url, Texts.Schedule_RelayUrl, "relay", null));
                Add(Fields.Muted(relay.Online ? Texts.Schedule_RelayOnline : Texts.Schedule_RelayOffline.Fill(("url", relay.Url))));
            }
        }
        // These braces are for the reader, not values to fill in.
        Add(Fields.Muted(Texts.Schedule_HookNote));
        Add(Field(Texts.Schedule_Skip, Texts.Schedule_SkipHint, Box(D.maxAge, Texts.Schedule_SkipExample, 180, Texts.Schedule_Skip, "age", v => D = D with { maxAge = v })));
        Add(Filters());
        Add(Field(Texts.Schedule_Replay, Texts.Schedule_TemplateHint, Box(o.replayKey, "{{headers.delivery-id}}", double.NaN, Texts.Schedule_Replay, "replay", v => O = O with { replayKey = v }, true)));
        Add(Fields.Muted(Texts.Schedule_ReplayNote));
        Add(Kit.Row(12, Field(Texts.Schedule_Coalesce, Texts.Schedule_TemplateHint, Box(o.coalesceKey, "{{body.id}}", 240, Texts.Schedule_Coalesce, "coalesce", v => O = O with { coalesceKey = v }, true)),
            Field(Texts.Schedule_Window, Texts.Schedule_WindowHint, Box(D.coalesceWindow, "120", 120, Texts.Schedule_Window, "window", v => D = D with { coalesceWindow = v }))));
        Add(Fields.Muted(Texts.Schedule_CoalesceNote));
        Add(Toggle(Texts.Schedule_Sign, Texts.Schedule_SignNote, D.requireSignature, v => { D = D with { requireSignature = v }; editor.Redraw(); }, "sign"));
        if (editor.Relay is not null && o.signature is null) Add(Fields.Muted(Texts.Schedule_RelaySign));
        if (editor.Task is not null)
        {
            Add(Kit.Line(8, ("Auto", SoftButton.Action(o.signature?.header == "x-fondation-signature" ? Texts.Schedule_NewSecret : Texts.Schedule_Generate, () => _ = editor.GenerateSecretAsync()).With(b => b.VerticalAlignment = VerticalAlignment.Top).Id("fd.schedule.generate")), ("*", Fields.Muted(Texts.Schedule_GenerateNote))));
            if (editor.NewSecret is { } secret) { Add(Address(secret, Texts.Schedule_Signing, "secret", null)); Add(Fields.Muted(Texts.Schedule_ShownOnce)); }
        }
        if (!D.requireSignature) return column;
        Add(Kit.Row(12, Field(Texts.Schedule_Header, "", Box(D.signatureHeader, "x-hub-signature-256", 200, Texts.Schedule_Header, "header", v => D = D with { signatureHeader = v }, true)),
            Field(Texts.Schedule_Prefix, "", Box(D.signaturePrefix, Texts.Schedule_PrefixNone, 110, Texts.Schedule_Prefix, "prefix", v => D = D with { signaturePrefix = v }, true)),
            Field(Texts.Schedule_Encoding, "", Pick(D.signatureEncoding, [new("hex", "hex"), new("base64", "base64")], v => D = D with { signatureEncoding = v }, Texts.Schedule_Encoding, "encoding", 110))));
        var typed = new PasswordBox { Password = D.signatureSecret, PlaceholderText = o.signature is null ? Texts.Schedule_SecretShared : Texts.Schedule_SecretKept, CornerRadius = new CornerRadius(8) }.Named(Texts.Schedule_Secret, "fd.schedule.typedSecret");
        typed.PasswordChanged += (_, _) => D = D with { signatureSecret = typed.Password };
        Add(Field(Texts.Schedule_Secret, "", typed));
        return column;
    }

    private StackPanel Filters()
    {
        var filters = O.filters;
        void Set(int i, ScheduleFilter f) => O = O with { filters = [.. O.filters.Select((x, n) => n == i ? f : x)] };
        var column = Kit.Column(8, Kit.Line(8, ("*", Kit.Text(Texts.Schedule_Filters, 13, "SettingsStrong", FontWeights.Medium)),
            ("Auto", filters.Count < 8 ? SoftButton.Action(Texts.Schedule_AddFilter, () => { O = O with { filters = [.. O.filters, new("", "equals", "")] }; editor.Redraw(); }, height: 24, icon: AppIcon.Add).Id("fd.schedule.addFilter") : null)));
        for (var n = 0; n < filters.Count; n++)
        {
            var (i, f) = (n, filters[n]);
            string Name(string text) => text.Fill(("n", i + 1));
            column.Children.Add(Kit.Line(6, ("Auto", Box(f.path, "body.action", 160, Name(Texts.Schedule_FilterPath), $"filter.{i}.path", v => Set(i, O.filters[i] with { path = v }), true)),
                ("Auto", Pick(f.op, [new("equals", Texts.Schedule_Equals), new("notEquals", Texts.Schedule_NotEquals), new("in", Texts.Schedule_In), new("startsWith", Texts.Schedule_StartsWith), new("exists", Texts.Schedule_Exists)],
                    v => { Set(i, O.filters[i] with { op = v }); editor.Redraw(); }, Name(Texts.Schedule_FilterTest), $"filter.{i}.op", 130)),
                ("*", f.op == "exists" ? new Border() : Box(f.value, f.op == "in" ? "opened, reopened" : "opened", double.NaN, Name(Texts.Schedule_FilterValue), $"filter.{i}.value", v => Set(i, O.filters[i] with { value = v }))),
                ("Auto", SoftButton.OfIcon(AppIcon.Delete, Name(Texts.Schedule_FilterRemove), () => { O = O with { filters = [.. O.filters.Where((_, x) => x != i)] }; editor.Redraw(); }, 28, 14, "SettingsMuted").Id($"fd.schedule.filter.{i}.remove"))));
        }
        if (filters.Count > 0) column.Children.Add(Fields.Muted(Texts.Schedule_FilterNote));
        return column;
    }
}
