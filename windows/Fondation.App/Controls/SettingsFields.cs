using System.Text.Json;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace Fondation.App.Controls;

/// <summary>An option of a picker.</summary>
public sealed record PickerOption(string Value, string Label, string Detail = "", AppIcon Icon = AppIcon.None, uint[]? Dots = null);

/// <summary>The fields of a settings page: switch, picker, texts, numbers, lists, confirmations.</summary>
public static class Fields
{
    /// <summary>SSwitch.</summary>
    public static ToggleSwitch Switch(bool on, Action<bool> changed, string label = "")
    {
        var s = new ToggleSwitch { IsOn = on, OnContent = "", OffContent = "", MinWidth = 0, MinHeight = 0 };
        // Its template keeps 12 pixels for the texts we do not show.
        s.Margin = new Thickness(0, -4, -8, -4);
        s.Toggled += (_, _) => changed(s.IsOn);
        return label.Length == 0 ? s : s.Named(label);
    }

    /// <summary>
    /// SPicker: two or three short options are shown whole, the others in a menu. A value that is no option
    /// (an old setting) shows as it is.
    /// </summary>
    public static FrameworkElement Picker(string value, IReadOnlyList<PickerOption> options, Action<string> changed, string label = "", bool? segmented = null)
    {
        var plain = options.All(o => o.Detail.Length == 0 && o.Icon == AppIcon.None && o.Dots is null);
        var fits = options.Count is 2 or 3 && options.Any(o => o.Value == value) && options.All(o => o.Label.Length <= 12) && options.Sum(o => o.Label.Length) <= 28;
        if (segmented ?? (plain && fits)) return new Segmented([.. options.Select(o => (o.Value, o.Label))], value, changed, label);
        IReadOnlyList<PickerOption> all = options.Any(o => o.Value == value) ? options : [new(value, value), .. options];
        var now = value;
        var face = new ContentPresenter();
        var button = Dropdown(face, label);
        void Show()
        {
            var o = all.First(x => x.Value == now);
            face.Content = Kit.Row(6, o.Icon == AppIcon.None ? null : Kit.Icon(o.Icon, 14, "SettingsStrong"), Dots(o), Kit.Text(o.Label, 14, "SettingsStrong"));
            button.Named(label.Length == 0 ? o.Label : $"{label}, {o.Label}");
        }
        button.Click += (_, _) =>
        {
            var menu = new MenuFlyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
            foreach (var o in all)
            {
                var item = new ToggleMenuFlyoutItem { Text = o.Detail.Length == 0 ? o.Label : $"{o.Label}\n{o.Detail}", IsChecked = o.Value == now };
                if (o.Icon != AppIcon.None) item.Icon = Kit.Icon(o.Icon);
                item.Click += (_, _) => { now = o.Value; Show(); changed(now); };
                menu.Items.Add(item);
            }
            menu.ShowAt(button);
        };
        Show();
        return button;
    }

    private static StackPanel? Dots(PickerOption o) =>
        o.Dots is null ? null : Kit.Row(2, [.. o.Dots.Select(c => new Border { Width = 6, Height = 6, CornerRadius = new CornerRadius(3), Background = Tokens.Fixed(c) })]);

    /// <summary>SDropdownLabel, SScopeChip: a field that opens something.</summary>
    public static SoftButton Dropdown(UIElement face, string label = "", double height = 28, bool chevron = true) => new SoftButton
    {
        MinHeight = height, Padding = new Thickness(9, 0, 9, 0), HorizontalContentAlignment = HorizontalAlignment.Left, Content = Kit.Row(6, face, chevron ? Kit.Icon(AppIcon.Expand, 12, "SettingsNavMuted") : null),
    }.Colors("SettingsFill", "SettingsFillHover").Named(label);

    /// <summary>Text made larger in Windows: a field grows with it, or its letters are cut.</summary>
    private static readonly Windows.UI.ViewManagement.UISettings Large = new();

    /// <summary>STextField. Return and the loss of the focus are told; see <see cref="Commit"/> to save.</summary>
    public static TextBox Text(string value, string placeholder, double width = 260, bool mono = false, double height = 28, string label = "")
    {
        var box = new TextBox
        {
            Text = value, PlaceholderText = placeholder, MinHeight = height, Height = height * Math.Max(1, Large.TextScaleFactor), FontSize = mono ? 13 : 14, CornerRadius = new CornerRadius(8), Padding = new Thickness(11, height > 30 ? 6 : 3, 8, 0),
            BorderThickness = new Thickness(1), VerticalContentAlignment = VerticalAlignment.Center,
        };
        if (mono) box.FontFamily = Families.Mono;
        if (!double.IsNaN(width)) box.Width = width;
        return box.Named(label.Length > 0 ? label : placeholder);
    }

    /// <summary>
    /// SCommitField: saves on Return and when the focus leaves; with <paramref name="autosave"/> also 600 ms after
    /// the last key. Nothing is saved when the text is the one it started with.
    /// </summary>
    public static T Commit<T>(this T box, Action<string> save, bool autosave = false) where T : TextBox
    {
        var saved = box.Text;
        var round = 0;
        void Go()
        {
            round++;
            if (box.Text == saved) return;
            saved = box.Text;
            save(saved);
        }
        box.LostFocus += (_, _) => Go();
        box.Unloaded += (_, _) => Go();
        box.KeyDown += (_, e) => { if (e.Key == VirtualKey.Enter && !box.AcceptsReturn) { Go(); e.Handled = true; } };
        if (autosave) box.TextChanged += async (_, _) =>
        {
            var mine = ++round;
            await Task.Delay(600);
            if (mine == round && box.FocusState != FocusState.Unfocused) Go();
        };
        return box;
    }

    /// <summary>STextArea.</summary>
    public static TextBox Area(string value, string placeholder, double height = 96, string label = "", bool mono = false) =>
        // The text after AcceptsReturn: a field of one line keeps the first line only.
        Text("", placeholder, double.NaN, mono, height, label).With(b => { b.AcceptsReturn = true; b.Text = value; b.TextWrapping = TextWrapping.Wrap; b.VerticalContentAlignment = VerticalAlignment.Top; });

    /// <summary>SStepperField: a number that stays in its range; what is no number goes back.</summary>
    public static TextBox Number(int value, int least, int most, Action<int> changed, string label, double width = 80)
    {
        var now = value;
        var box = Text(value.ToString(), "", width, label: label).With(b => { b.TextAlignment = TextAlignment.Center; b.FontSize = 13; b.Padding = new Thickness(4, 4, 4, 0); });
        return box.Commit(text =>
        {
            if (int.TryParse(text, out var typed) && Math.Clamp(typed, least, most) is var next && next != now) { now = next; changed(next); }
            box.Text = now.ToString();
        });
    }

    /// <summary>SStepper: minus, the number, plus, the unit.</summary>
    public static FrameworkElement Stepper(int value, int least, int most, Action<int> changed, string label = "", string unit = "", int step = 1)
    {
        var now = value;
        var name = label.Length == 0 ? "" : char.ToUpper(label[0]) + label[1..];
        TextBox? box = null;
        void Set(int next)
        {
            next = Math.Clamp(next, least, most);
            if (next != now) { now = next; changed(next); }
            box!.Text = now.ToString();
        }
        box = Text(value.ToString(), "", 56, label: unit.Length == 0 ? label : Texts.Setting_InUnit.Fill(("label", name), ("unit", unit)));
        box.TextAlignment = TextAlignment.Center;
        box.Padding = new Thickness(2, 3, 2, 0);
        box.Background = Tokens.Clear;
        box.Commit(text => { if (int.TryParse(text, out var typed)) Set(typed); else box.Text = now.ToString(); });
        SoftButton Side(AppIcon icon, string tip, int by) => SoftButton.OfIcon(icon, tip.Fill(("label", label)).Trim(), () => Set(now + by), 28, 16, "SettingsStrong").With(b => b.Width = 34);
        return Kit.Row(8, Kit.Box(Kit.Row(0, Side(AppIcon.Minus, Texts.Setting_Decrease, -step), box, Side(AppIcon.Add, Texts.Setting_Increase, step)), "SettingsFill"),
            unit.Length == 0 ? null : Kit.Text(unit, 14, "SettingsMuted"));
    }

    /// <summary>SSlider.</summary>
    public static Slider Slider(double value, double least, double most, Action<double> changed, string label, double step = 1, double width = 200)
    {
        var s = new Slider { Minimum = least, Maximum = most, StepFrequency = step, SmallChange = step, Value = value, Width = width, IsThumbToolTipEnabled = false, MinHeight = 24 };
        s.ValueChanged += (_, e) => changed(e.NewValue);
        return s.Named(label);
    }

    /// <summary>STimeField: 12 hours with AM and PM, as the Mac shows it whatever the locale.</summary>
    public static FrameworkElement Time(int minutes, Action<int> changed)
    {
        var now = minutes;
        var text = Kit.Text(Words(minutes), 14, "SettingsStrong");
        var button = new SoftButton
        {
            Width = 126, MinHeight = 28, Padding = new Thickness(11, 0, 11, 0), HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Content = Kit.Line(6, ("*", text), ("Auto", Kit.Icon(AppIcon.Clock, 14, "SettingsMuted"))),
        }.Colors("SettingsFill", "SettingsFillHover").Named(Texts.Setting_Time);
        AutomationProperties.SetItemStatus(button, text.Text);
        button.Click += (_, _) =>
        {
            var picker = new TimePickerFlyout { Time = TimeSpan.FromMinutes(now), MinuteIncrement = 1, ClockIdentifier = "12HourClock" };
            picker.TimePicked += (_, e) =>
            {
                now = (int)e.NewTime.TotalMinutes;
                text.Text = Words(now);
                AutomationProperties.SetItemStatus(button, text.Text);
                changed(now);
            };
            picker.ShowAt(button);
        };
        return button;
    }

    internal static string Words(int minutes) => $"{(minutes / 60 + 11) % 12 + 1:00}:{minutes % 60:00} {(minutes >= 720 ? "PM" : "AM")}";

    /// <summary>SChip.</summary>
    public static FrameworkElement Chip(string text, Action remove) =>
        Kit.Box(Kit.Row(5, Kit.Text(text, 12, "SettingsStrong"), SoftButton.OfIcon(AppIcon.Close, Texts.Setting_Remove.Fill(("text", text)), remove, 16, 9, "SettingsMuted")),
            "SettingsFillStrong", radius: 11, padding: new Thickness(8, 0, 6, 0)).With(b => b.MinHeight = 22);

    /// <summary>SStringList: texts kept as a JSON list; what is typed is cut at the commas.</summary>
    public static FrameworkElement List(string json, string placeholder, Action<string> changed, string addLabel = "", string label = "")
    {
        List<string> items;
        try { items = JsonSerializer.Deserialize<List<string>>(json.Length == 0 ? "[]" : json) ?? []; }
        catch (JsonException) { items = []; }
        var chips = new WrapRow(6);
        var box = Text("", placeholder, double.NaN, height: 32, label: label);
        var add = SoftButton.Action(addLabel.Length == 0 ? Texts.Setting_Add : addLabel, height: 32, icon: AppIcon.Add).With(b => b.IsEnabled = false);
        void Save() { changed(JsonSerializer.Serialize(items)); Draw(); }
        void Draw()
        {
            chips.Children.Clear();
            foreach (var i in items) chips.Children.Add(Chip(i, () => { items.Remove(i); Save(); }));
        }
        void Add()
        {
            var next = items.Concat(box.Text.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)).Distinct().ToList();
            box.Text = "";
            if (next.Count == items.Count) return;
            items = next;
            Save();
        }
        box.TextChanged += (_, _) => add.IsEnabled = box.Text.Trim().Length > 0;
        box.KeyDown += (_, e) => { if (e.Key == VirtualKey.Enter) { Add(); e.Handled = true; } };
        add.Does(Add);
        Draw();
        return Kit.Column(8, Kit.Line(7, ("*", box), ("Auto", add)), chips);
    }

    /// <summary>SConfirmButton: asks before it acts. <paramref name="face"/> is any button.</summary>
    public static T Confirm<T>(this T face, string title, string message, Action run, string confirm = "", bool destructive = false) where T : Button
    {
        face.Click += async (_, _) => { if (await Dialogs.AskAsync(face.XamlRoot, title, message, confirm.Length == 0 ? Texts.Setting_Continue : confirm, destructive)) run(); };
        return face;
    }

    /// <summary>
    /// SScopeBar: which project and which machine the page speaks of. <paramref name="projects"/>: id and name;
    /// the id "" is all, "none" the threads without one.
    /// </summary>
    public static FrameworkElement ScopeBar(string scope, IReadOnlyList<(string Id, string Name)> projects, string environment, Action<string> changed, bool on = false)
    {
        string NameOf(string id) => id switch { "" => Texts.Scope_AllProjects, "none" => Texts.Scope_NoProject, _ => projects.FirstOrDefault(p => p.Id == id).Name ?? Texts.Scope_AllProjects };
        var text = Kit.Text(NameOf(scope), 14, "SettingsStrong", FontWeights.Medium);
        var chip = Dropdown(text).Named(Texts.Scope_Project.Fill(("name", text.Text)));
        chip.Click += (_, _) =>
        {
            var menu = new MenuFlyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
            void Item(string id)
            {
                var i = new ToggleMenuFlyoutItem { Text = NameOf(id), IsChecked = id == scope };
                i.Click += (_, _) => { scope = id; text.Text = NameOf(id); chip.Named(Texts.Scope_Project.Fill(("name", text.Text))); changed(id); };
                menu.Items.Add(i);
            }
            Item("");
            Item("none");
            if (projects.Count > 0) menu.Items.Add(new MenuFlyoutSeparator());
            foreach (var p in projects) Item(p.Id);
            menu.ShowAt(chip);
        };
        var machine = Dropdown(Kit.Row(6, on ? Kit.Icon(AppIcon.Laptop, 16, "SettingsNavMuted") : null, Kit.Text(environment, 14, "SettingsStrong", FontWeights.Medium)))
            .Named(Texts.Scope_Environment.Fill(("name", environment)));
        machine.Click += (_, _) => new MenuFlyout { Items = { new ToggleMenuFlyoutItem { Text = environment, IsChecked = true } } }.ShowAt(machine);
        return Kit.Row(6, Kit.Text(Texts.Scope_ApplyingFor, 14, "SettingsMuted"), chip, Kit.Text(on ? Texts.Scope_On : Texts.Scope_Across, 14, "SettingsMuted"), machine).Pad(16, 0, 16, 32);
    }

    /// <summary>SMuted: a remark, to select and copy.</summary>
    public static TextBlock Muted(string text, bool mono = false) =>
        Kit.Text(text, mono ? 12 : 12.5, "TextMuted", wrap: true, mono: mono).With(t => t.IsTextSelectionEnabled = true);
}

/// <summary>Children one after the other, on as many lines as it takes.</summary>
public sealed partial class WrapRow(double spacing) : Panel
{
    protected override Windows.Foundation.Size MeasureOverride(Windows.Foundation.Size available)
    {
        double x = 0, y = 0, line = 0, width = 0;
        foreach (var c in Children)
        {
            c.Measure(available);
            if (x > 0 && x + c.DesiredSize.Width > available.Width) { y += line + spacing; x = line = 0; }
            x += c.DesiredSize.Width + spacing;
            width = Math.Max(width, x - spacing);
            line = Math.Max(line, c.DesiredSize.Height);
        }
        return new(Math.Max(0, width), y + line);
    }

    protected override Windows.Foundation.Size ArrangeOverride(Windows.Foundation.Size final)
    {
        double x = 0, y = 0, line = 0;
        var row = new List<(UIElement Child, double X)>();
        // Each in the middle of its line, once its height is known.
        void Place()
        {
            foreach (var (c, left) in row) c.Arrange(new(left, y + (line - c.DesiredSize.Height) / 2, c.DesiredSize.Width, c.DesiredSize.Height));
            row.Clear();
        }
        foreach (var c in Children)
        {
            var d = c.DesiredSize;
            if (x > 0 && x + d.Width > final.Width) { Place(); y += line + spacing; x = line = 0; }
            row.Add((c, x));
            x += d.Width + spacing;
            line = Math.Max(line, d.Height);
        }
        Place();
        return final;
    }
}

/// <summary>Questions over the window.</summary>
public static class Dialogs
{
    private static ContentDialog? open;

    /// <summary>True for the confirm button. One question at a time: a second one is answered no.</summary>
    public static async Task<bool> AskAsync(XamlRoot root, string title, string message, string confirm, bool destructive = false, string cancel = "")
    {
        if (open is not null) return false;
        open = new ContentDialog
        {
            XamlRoot = root, Title = title, Content = Kit.Text(message, 14, "FgMuted", wrap: true), PrimaryButtonText = confirm,
            CloseButtonText = cancel.Length == 0 ? Texts.Setting_Cancel : cancel, DefaultButton = destructive ? ContentDialogButton.Close : ContentDialogButton.Primary,
            RequestedTheme = ((FrameworkElement)root.Content).ActualTheme,
        };
        try { return await open.ShowAsync() == ContentDialogResult.Primary; }
        finally { open = null; }
    }
}
