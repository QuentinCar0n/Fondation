using System.Globalization;
using Fondation.App.Chats;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.ChatViews;

/// <summary>The card of the small dialogs of the sidebar (SidebarDialog of MacChrome.swift): 420 wide, a title, a foot of buttons.</summary>
internal static class DialogCard
{
    public static Border Of(string title, string subtitle, string id, params UIElement?[] parts)
    {
        var words = subtitle.Length == 0 ? null : Kit.Text(subtitle, 13, "FgMuted", wrap: true);
        var column = Kit.Column(16, [Kit.Column(4, Kit.Text(title, 16, "TextStrong", FontWeights.SemiBold, wrap: true).Heading(1), words), .. parts]);
        return Kit.Box(column, "Popover", "Hairline", 12, new Thickness(20)).With(b => { b.Width = 420; Motion.Shadow(b, 48); b.TakesFocus(); }).Named(title, id);
    }

    /// <summary>The keyboard starts in the card, on its first control unless one of its own took it: Escape and Tab then work.</summary>
    public static T TakesFocus<T>(this T card) where T : FrameworkElement
    {
        card.Loaded += (_, _) => card.DispatcherQueue.TryEnqueue(() =>
        {
            if (card.XamlRoot is null) return;
            for (var at = FocusManager.GetFocusedElement(card.XamlRoot) as DependencyObject; at is not null; at = VisualTreeHelper.GetParent(at)) if (at == card) return;
            if (FocusManager.FindFirstFocusableElement(card) is Control first) first.Focus(FocusState.Programmatic);
        });
        return card;
    }

    public static SoftButton Button(string title, Action click, bool primary = false)
    {
        var b = new SoftButton
        {
            MinHeight = 28, Padding = new Thickness(12, 0, 12, 0), CornerRadius = new CornerRadius(7), Content = Kit.Text(title, 13, primary ? "OnAccent" : "Fg", FontWeights.Medium),
        };
        return b.Colors(primary ? "Accent" : "Pill", "Fg06").Does(click).Named(title);
    }

    public static Grid Foot(UIElement? start, params UIElement[] buttons) => Kit.Line(8, ("*", start ?? new Border()), ("Auto", Kit.Row(8, buttons)));

    /// <summary>Enter anywhere in the card is the main button.</summary>
    public static T Submits<T>(this T card, Action submit) where T : FrameworkElement
    {
        card.KeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Enter || e.OriginalSource is Microsoft.UI.Xaml.Controls.Primitives.ButtonBase) return;
            submit();
            e.Handled = true;
        };
        return card;
    }

    public static StackPanel Field(string label, UIElement field) => Kit.Column(6, Kit.Text(label, 12.5, "FgMuted", FontWeights.Medium), field);
}

/// <summary>"New group", "Rename group".</summary>
public sealed partial class GroupDialog : UserControl
{
    public GroupDialog(ListContext context, GroupRequest request, Action close)
    {
        IsTabStop = false;
        var renaming = request.Renaming is not null;
        var name = Fields.Text(request.Renaming ?? "", Texts.Groups_Name, double.NaN, height: 32).Id("fd.group.name");
        void Save()
        {
            var text = name.Text.Trim();
            if (text.Length == 0) return;
            if (request.Renaming is { } old) context.List.OpenGroup(old);
            _ = context.Chats.GroupAsync(request.Ids, text);
            close();
        }
        Content = DialogCard.Of(renaming ? Texts.Groups_Rename : Texts.Groups_NewTitle, "", "fd.group.dialog", name,
            DialogCard.Foot(null, DialogCard.Button(Texts.Setting_Cancel, close), DialogCard.Button(renaming ? Texts.Groups_Save : Texts.Groups_Create, Save, true).Id("fd.group.save"))).Submits(Save);
        Loaded += (_, _) => { name.Focus(FocusState.Programmatic); name.SelectAll(); };
    }
}

/// <summary>"Custom snooze": a day and an hour, or a duration.</summary>
public sealed partial class SnoozeDialog : UserControl
{
    public SnoozeDialog(ListContext context, IReadOnlyList<string> ids, Action close)
    {
        IsTabStop = false;
        var byDuration = false;
        var error = Kit.Text("", 12.5, "Removed", wrap: true).Shown(false).Id("fd.snooze.error");
        AutomationProperties.SetLiveSetting(error, AutomationLiveSetting.Assertive);
        void Say(string words) { error.Text = words; error.Shown(words.Length > 0); }

        var date = new CalendarDatePicker
        {
            Date = DateTimeOffset.Now.Date.AddDays(1), MinDate = DateTimeOffset.Now.Date, DateFormat = "{month.abbreviated} {day.integer}, {year.full}", MinHeight = 32,
            HorizontalAlignment = HorizontalAlignment.Stretch, CornerRadius = new CornerRadius(8), Language = "en-US",
        }.Named(Texts.Snooze_ChooseDate, "fd.snooze.date");
        date.DateChanged += (_, _) => Say("");
        var minutes = 9 * 60;
        var time = Fields.Time(minutes, m => { minutes = m; Say(""); }).Id("fd.snooze.time");
        var moment = Kit.Line(12, ("*", DialogCard.Field(Texts.Snooze_Date, date)), ("Auto", DialogCard.Field(Texts.Snooze_Time, time)));

        var amount = Fields.Text("2", "", 72, height: 32, label: Texts.Snooze_For).Id("fd.snooze.amount");
        amount.TextAlignment = TextAlignment.Center;
        amount.Padding = new Thickness(6, 6, 6, 0);
        amount.TextChanged += (_, _) => Say("");
        void Step(int by) => amount.Text = Rust.StepCustomSnooze(amount.Text, by);
        var unit = "hours";
        var units = Fields.Picker(unit, [new("minutes", Texts.Snooze_Minutes), new("hours", Texts.Snooze_Hours), new("days", Texts.Snooze_Days)], u => { unit = u; Say(""); }, Texts.Snooze_Unit, false);
        var duration = Kit.Row(16, DialogCard.Field(Texts.Snooze_For, Kit.Row(4, SoftButton.OfIcon(AppIcon.Minus, Texts.Snooze_Less, () => Step(-1), 32, 12), amount, SoftButton.OfIcon(AppIcon.Add, Texts.Snooze_More, () => Step(1), 32, 12))),
            DialogCard.Field(Texts.Snooze_Unit, units)).Shown(false);
        var kind = new Segmented([("date", Texts.Snooze_DateAndTime), ("duration", Texts.Snooze_Duration)], "date", k =>
        {
            byDuration = k == "duration";
            moment.Shown(!byDuration);
            duration.Shown(byDuration);
            Say("");
        }, Texts.Snooze_Kind).Id("fd.snooze.kind");

        void Save()
        {
            var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            long until;
            if (byDuration)
            {
                if (Rust.CustomSnoozeMs(amount.Text, unit) is not { } ms) { Say(Texts.Snooze_BadDuration); return; }
                until = now + ms;
            }
            else
            {
                until = date.Date is { } day ? WallClock.Ms(day.Date.AddMinutes(minutes)) : 0;
                if (until <= now) { Say(Texts.Snooze_BadDate); return; }
            }
            _ = context.Chats.SnoozeAsync(ids, until);
            close();
        }
        var edit = SoftButton.OfIcon(AppIcon.Settings, Texts.Snooze_Edit, () => { close(); context.Services.OpenSettings("threads"); });
        Content = DialogCard.Of(Texts.Snooze_Title, Texts.Snooze_Detail, "fd.snooze.dialog", kind, new Grid { Children = { moment, duration } }, error,
            DialogCard.Foot(edit.With(b => b.HorizontalAlignment = HorizontalAlignment.Left), DialogCard.Button(Texts.Setting_Cancel, close), DialogCard.Button(Texts.Snooze_Confirm, Save, true).Id("fd.snooze.save"))).Submits(Save);
    }
}

/// <summary>"Move thread to project".</summary>
public sealed partial class MoveDialog : UserControl
{
    public MoveDialog(ListContext context, string id, Action close)
    {
        IsTabStop = false;
        var (services, thread) = (context.Services, context.List.Thread(id));
        ProjectInfo? chosen = null;
        var rows = new StackPanel();
        var search = Fields.Text("", Texts.Projects_Search, double.NaN, height: 32, label: Texts.Projects_SearchLabel).Id("fd.move.search");
        var move = DialogCard.Button(Texts.MoveThread_Confirm, () => { }, true).Id("fd.move.confirm");
        void Draw()
        {
            var q = search.Text.Trim();
            var others = services.Shell.Projects.Where(p => p.Id != thread?.projectId).ToList();
            var found = others.Where(p => q.Length == 0 || p.Name.Contains(q, StringComparison.CurrentCultureIgnoreCase)).ToList();
            rows.Children.Clear();
            foreach (var p in found)
            {
                rows.Children.Add(SoftButton.OfRow(Kit.Line(8, ("Auto", new ProjectBadge { ProjectName = p.Name, Size = 16 }), ("Auto", Kit.Text(p.Name, 14, "Fg").With(t => t.MaxWidth = 170)),
                    ("*", Kit.Text(Tail(p.RootPath), 11, "FgMuted").Tip(p.RootPath)), ("Auto", chosen == p ? Kit.Icon(AppIcon.Check, 13, "Fg") : null)).With(g => g.Padding = new Thickness(8, 0, 8, 0)),
                    () => { chosen = p; Draw(); }, 32, 6).Named(p.Name, "fd.move." + p.Id).State(chosen == p ? "selected" : ""));
            }
            if (found.Count == 0) rows.Children.Add(Kit.Text(others.Count == 0 ? Texts.MoveThread_NoOther : Texts.Projects_NoMatch, 13, "FgMuted").Pad(8, 8, 8, 8));
            move.IsEnabled = chosen is not null;
        }
        move.Click += (_, _) => { if (chosen is { } p) { _ = context.Chats.MoveAsync(id, p); close(); } };
        search.TextChanged += (_, _) => Draw();
        var ways = Kit.Row(4,
            SoftButton.Ghost(Texts.MoveThread_ChooseFolder, () =>
            {
                close();
                services.Shell.Overlays.Show(OverlayIds.AddProject, new AddProjectRequest(ProjectSource.LocalFolder, async folder =>
                {
                    var answer = await services.Core.PostAsync("/api/sources/local", new { path = folder });
                    if (answer.Json is { } json && json.TryGetProperty("project_id", out var p) && p.GetString() is { } project) await context.Chats.MoveAsync(id, new(project, Path.GetFileName(folder.TrimEnd('\\')), folder));
                    else services.Toasts.Show(ToastKind.Error, Texts.MoveThread_Failed, answer.Failure);
                }));
            }, text: "Fg"),
            SoftButton.Ghost(Texts.MoveThread_Without, close, text: "Fg"),
            SoftButton.Ghost(Texts.MoveThread_CheckAgain, async () => { await services.Core.RefreshAsync(); Draw(); }, text: "Fg"));
        Content = DialogCard.Of(Texts.MoveThread_Title, Texts.MoveThread_Detail.Fill(("title", thread?.title)), "fd.move.dialog", search, new ScrollViewer { Content = rows, MaxHeight = 220 }, ways.Pad(-6, 0, 0, 0),
            DialogCard.Foot(null, DialogCard.Button(Texts.Setting_Cancel, close), move));
        Loaded += (_, _) => search.Focus(FocusState.Programmatic);
        Draw();
    }

    /// <summary>The end of a long path says more than its start.</summary>
    private static string Tail(string path) => path.Length <= 34 ? path : "…" + path[^33..];
}

/// <summary>"Move thread to another machine": the choice is there, the move is not yet, as on the Mac.</summary>
public sealed partial class ContinueDialog : UserControl
{
    public ContinueDialog(ListContext context, Action close)
    {
        IsTabStop = false;
        var services = context.Services;
        void Draw()
        {
            var machines = context.Chats.Machines;
            var cancel = DialogCard.Button(Texts.Setting_Cancel, close);
            if (machines.Count == 0)
            {
                Content = DialogCard.Of(Texts.Continue_Title, Texts.Continue_Detail, "fd.continue.dialog",
                    Kit.Column(6, Kit.Row(4, Kit.Text(Texts.Continue_None, 13, "Fg"), SoftButton.Ghost(Texts.Continue_Link, () => { close(); services.OpenSettings("devices"); }, size: 13, text: "AccentText")),
                        Kit.Text(Texts.Continue_NoneDetail, 12.5, "FgMuted", wrap: true)), DialogCard.Foot(null, cancel));
                return;
            }
            string State(LinkedMachine m) => m.Status == "paired" ? Texts.Continue_Waiting : Texts.Continue_Unavailable;
            var note = Kit.Text("", 12.5, "Amber").Shown(false);
            var buttons = Kit.Row(8, cancel);
            void Fail(LinkedMachine m)
            {
                services.Toasts.Show(ToastKind.Warning, Texts.MoveThread_Failed, Texts.Continue_Failed.Fill(("name", m.Name)));
                close();
            }
            var picker = Fields.Picker("", [new("", Texts.Continue_Choose), .. machines.Select(m => new PickerOption(m.Id, m.Status == "connected" ? m.Name : $"{m.Name} · {State(m)}"))], id =>
            {
                while (buttons.Children.Count > 1) buttons.Children.RemoveAt(1);
                var m = machines.FirstOrDefault(x => x.Id == id);
                note.Shown(m is not null && m.Status != "connected");
                if (m is null) return;
                note.Text = State(m);
                buttons.Children.Add(DialogCard.Button(Texts.Continue_AddAndMove, () => Fail(m)));
                buttons.Children.Add(DialogCard.Button(Texts.MoveThread_Confirm, () => Fail(m), true));
            }, Texts.Continue_Machine, false);
            Content = DialogCard.Of(Texts.Continue_Title, Texts.Continue_Detail, "fd.continue.dialog", Kit.Column(6, picker, note), Kit.Line(8, ("*", new Border()), ("Auto", buttons)));
        }
        Draw();
        Loaded += async (_, _) => { await context.Chats.LoadMachinesAsync(); Draw(); };
    }
}
