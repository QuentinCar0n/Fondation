using System.Globalization;
using Fondation.App.BrowserViews;
using Fondation.App.Controls;
using Fondation.App.Devices;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;
using Windows.System;

namespace Fondation.App.DeviceViews;

/// <summary>An open device (DeviceOpenView): its screen, the rail of its controls, its tools, the way to the other live ones.</summary>
internal sealed partial class DeviceOpenPage : GroupView
{
    private readonly AppServices services;
    private readonly DevicesModel devices;
    private readonly OpenDevice open;
    private readonly DevicePicture picture;
    private readonly TextBlock error = Kit.Text("", 12, "Removed", wrap: true).Id("fd.panel.device.actionError"), saved = Kit.Text("", 12, "TextMuted");
    private readonly StackPanel waiting;
    private readonly TextBlock waitingText = Kit.Text("", 12, "TextMuted");
    private readonly Border rail, sheet = new() { BorderBrush = Tokens.Brush("Border"), BorderThickness = new Thickness(1, 0, 0, 0), Background = Tokens.Brush("Canvas") };
    private readonly SoftButton errorLine;
    private readonly DeviceTypeBar type;
    private readonly DeviceTouchView touch;
    private string shownRail = "";
    private bool toolsOpen;

    public DeviceOpenPage(AppServices services, DevicesModel devices, DeviceInfo device, List<DeviceInfo> live)
    {
        (this.services, this.devices) = (services, devices);
        open = new OpenDevice(services, devices, device);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        picture = new DevicePicture(devices, device, DeviceProfile.Focus);
        touch = new DeviceTouchView(open, picture);
        type = new DeviceTypeBar(open);
        waiting = Kit.Column(8, new ProgressRing { Width = 18, Height = 18, MinWidth = 0, MinHeight = 0 }, waitingText).With(c => { c.HorizontalAlignment = HorizontalAlignment.Center; c.VerticalAlignment = VerticalAlignment.Center; });
        errorLine = SoftButton.OfRow(error, open.DismissError, radius: 0).With(b => b.Padding = new Thickness(12, 8, 12, 8));
        rail = new Border { CornerRadius = new CornerRadius(22), Padding = new Thickness(8), Background = Tokens.Brush("Canvas", 0.8), BorderBrush = Tokens.Brush("Border", 0.5), BorderThickness = new Thickness(1), HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 8, 0) }.Named(Texts.Device_Controls, "fd.device.rail");
        var stage = Kit.Stack(0, ("Auto", errorLine), ("Auto", saved.Pad(12, 6, 12, 6)), ("*", new Grid { Children = { Kit.Stack(10, ("*", touch), ("Auto", type)), waiting } }.With(g => g.Margin = new Thickness(16, 16, 72, 16))));
        var railView = new ScrollViewer { Content = rail, HorizontalScrollMode = ScrollMode.Disabled, HorizontalAlignment = HorizontalAlignment.Right, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden, VerticalContentAlignment = VerticalAlignment.Center };
        var left = new Grid { Children = { stage, railView } };
        var room = new Grid { ColumnDefinitions = { new() { Width = new GridLength(1, GridUnitType.Star) }, new() { Width = GridLength.Auto } }, Children = { left, sheet } };
        void Fit()
        {
            // Beside the screen when there is room, else over it.
            var wide = room.ActualWidth >= 700;
            Grid.SetColumn(sheet, wide ? 1 : 0);
            sheet.HorizontalAlignment = HorizontalAlignment.Right;
            sheet.Width = Math.Min(288, Math.Max(200, room.ActualWidth));
        }
        sheet.Shown(false);
        room.SizeChanged += (_, _) => Fit();
        Content = Kit.Stack(0, ("Auto", live.Count > 1 ? Jump(device, live) : null), ("*", room));
        this.Named(device.name, "fd.device.open");
        KeyDown += (_, e) =>
        {
            // With Alt, not Ctrl+Alt: the drivers of the screen take those.
            if (!ChatViews.RowSurface.Down(VirtualKey.Control) || !ChatViews.RowSurface.Down(VirtualKey.Menu) || e.Key is not (VirtualKey.Left or VirtualKey.Right)) return;
            e.Handled = true;
            devices.Panel?.OpenDevice(Rust.NeighborDevice(live, device.id, e.Key == VirtualKey.Left ? -1 : 1));
        };
        this.While(() => { open.Changed += Draw; picture.Changed += Draw; _ = open.LoadAsync(); }, () => { open.Changed -= Draw; picture.Changed -= Draw; });
        Draw();
    }

    private void Draw()
    {
        error.Text = open.ErrorText;
        errorLine.Shown(open.Error is not null).Tip(open.Error ?? "");
        saved.Text = open.Saved is { } f ? Texts.Device_Saved.Fill(("file", f)) : "";
        saved.Shown(open.Saved is not null);
        var shown = picture.Size is not null;
        waiting.Shown(!shown);
        waitingText.Text = picture.Waiting;
        touch.Opacity = shown ? 1 : 0;
        type.Shown(shown && open.CanTouch);
        Rail(shown);
    }

    // The rail

    private void Rail(bool shown)
    {
        var d = open.Detail;
        var state = $"{shown}{open.CanTouch}{d?.appearance}{d?.textSize}{toolsOpen}{open.Capturing}";
        if (state == shownRail) return;
        shownRail = state;
        SoftButton Button(AppIcon icon, string label, Action run, string id, bool on = true, string off = "", bool pressed = false)
        {
            var b = new SoftButton { Width = 28, Height = 28, CornerRadius = new CornerRadius(6), Content = Kit.Icon(icon, 15, "Text") }.Colors(pressed ? "Pill" : null, "Fg06").Does(run).Named(label, "fd.panel.device." + id);
            DeviceSurface.Set(b, on);
            // Windows shows no tip over a control that is off: its name says why.
            if (!on && off.Length > 0) AutomationProperties.SetHelpText(b, off);
            return b.Tip(on || off.Length == 0 ? label : off).State(pressed ? "pressed" : "");
        }
        static Border Line() => new() { Width = 20, Height = 1, Background = Tokens.Brush("Border", 0.7), Margin = new Thickness(0, 4, 0, 4) };
        void Key(string key) => _ = open.SendAsync(new DeviceInput.Key(key));
        var dark = d?.appearance == "dark";
        SoftButton? size = null, more = null;
        size = Button(AppIcon.Text, Texts.Device_TextSize, () => Activity.ShowMenu(size!, [.. Rust.DeviceToolChoices().textSizes.Select(t => new ActivityMenuItem(t.id, t.label) { Checked = t.id == d?.textSize, Run = () => Act(new DeviceAction.SetTextSize(t.id)) })], true), "textSize", d?.textSize is not null);
        more = Button(AppIcon.More, Texts.Device_More, () => Activity.ShowMenu(more!,
        [
            new("float", Texts.Device_Float) { Icon = AppIcon.Layers, Run = () => { devices.Panel?.FloatDevice(open.Device.id); } }, new("close", Texts.Device_ClosePanel) { Icon = AppIcon.Close, Run = ClosePanel },
            new("off", Texts.Device_PowerOff) { Icon = AppIcon.StopCircle, Destructive = true, SeparatorBefore = true, Run = () => _ = devices.Panel?.StopDevices([open.Device.id]) },
        ], true), "more");
        rail.Child = Kit.Column(4, Button(AppIcon.Tiles, Texts.Device_All, () => devices.Panel?.OpenDevice(null), "back"), Line(),
            Button(AppIcon.Home, Texts.Device_Home, () => Key("home"), "home", open.CanTouch, Texts.Device_HomeOff), Button(AppIcon.Turn, Texts.Device_Rotate, () => _ = open.RotateAsync(), "rotate", open.CanTouch, Texts.Device_RotateOff), Line(),
            Button(dark ? AppIcon.Sun : AppIcon.Contrast, dark ? Texts.Device_Light : Texts.Device_Dark, () => Act(new DeviceAction.SetAppearance(dark ? "light" : "dark")), "appearance", d?.appearance is not null), size,
            Button(AppIcon.Wrench, Texts.Device_Tools, () => Tools(!toolsOpen), "tools", pressed: toolsOpen),
            Button(AppIcon.Camera, open.Capturing ? Texts.Device_Shooting : Texts.Device_Shot, () => _ = open.CaptureAsync(new CaptureStore(services.Log).Folder), "screenshot", shown && !open.Capturing), more, Line(),
            Button(AppIcon.Extension, Texts.Device_3D, () => { }, "3d", false, Texts.Device_3DOff), Button(AppIcon.Device, Texts.Device_Flat, () => { }, "flat", shown, pressed: true));
        foreach (var c in ((StackPanel)rail.Child).Children.Cast<FrameworkElement>()) c.HorizontalAlignment = HorizontalAlignment.Center;
    }

    private void Act(DeviceAction action) => _ = open.ActAsync(action);

    private void ClosePanel()
    {
        devices.Panel?.OpenDevice(null);
        services.Shell.Panel = services.Shell.Panel.CloseTab(Surfaces.SurfaceOffer.DeviceId);
    }

    private void Tools(bool on)
    {
        toolsOpen = on;
        sheet.Child = on ? new DeviceTools(open, () => Tools(false)) : null;
        sheet.Shown(on);
        Rail(picture.Size is not null);
    }

    // The other live devices

    private Border Jump(DeviceInfo current, List<DeviceInfo> live)
    {
        var chips = Kit.Row(6);
        foreach (var d in live)
        {
            var on = d.id == current.id;
            UIElement face = on ? new Border { Width = 14, Height = 30, CornerRadius = new CornerRadius(4), Background = Tokens.Brush("Accent", 0.25), Child = Kit.Icon(AppIcon.Eye, 10, "Accent") }
                : new Border { Width = 14, Height = 30, CornerRadius = new CornerRadius(4), Background = Tokens.Fixed(0x0F0F0F), Child = new DevicePicture(devices, d, DeviceProfile.Peek) };
            chips.Children.Add(new SoftButton { Padding = new Thickness(4, 3, 8, 3), CornerRadius = new CornerRadius(7), Content = Kit.Row(6, face, Kit.Text(d.name, 12, "Text", on ? FontWeights.SemiBold : FontWeights.Normal)) }
                .Colors(on ? "Pill" : null, "Fg06", on ? "AccentBorder" : "CardBorder").Does(() => devices.Panel?.OpenDevice(d.id)).Tip((on ? Texts.Device_OpenNow : Texts.Device_JumpTo).Fill(("name", d.name))).Named((on ? Texts.Device_OpenNowName : Texts.Device_JumpTo).Fill(("name", d.name)), "fd.device.jump"));
        }
        var wall = SoftButton.OfIcon(AppIcon.Tiles, Texts.Device_Jump, () => devices.Panel?.OpenDevice(null), 28, 14, "Text").With(b => b.Background = Tokens.Brush("Pill", 0.6)).Id("fd.device.jump.all");
        return new Border { Padding = new Thickness(12, 6, 12, 6), BorderBrush = Tokens.Brush("Border"), BorderThickness = new Thickness(0, 0, 0, 1), Child = Kit.Line(8, ("Auto", wall), ("*", new ScrollViewer { Content = chips, HorizontalScrollMode = ScrollMode.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden, VerticalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled })) };
    }
}

/// <summary>"Tools" of an open device (DeviceToolsSheet). What only iOS has (Liquid Glass, VoiceOver...) is not built.</summary>
internal sealed partial class DeviceTools : GroupView
{
    /// <summary>The permissions Android has too.</summary>
    private static readonly HashSet<string> OnAndroid = ["camera", "microphone", "contacts", "calendar", "location", "notifications"];
    private readonly OpenDevice open;
    private readonly ContentControl body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false }, log = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
    private readonly ProgressRing ring = new() { Width = 12, Height = 12, MinWidth = 0, MinHeight = 0 };
    private string drawn = "", permission = "camera", url = "", package = "", latitude = "", longitude = "", app = "", alert = "";
    private bool logOpen;

    public DeviceTools(OpenDevice open, Action close)
    {
        this.open = open;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        var head = Kit.Line(8, ("Auto", Kit.Text(Texts.Device_ToolsTitle, 13, "TextStrong", FontWeights.Medium).Heading(1)), ("*", ring.With(r => r.HorizontalAlignment = HorizontalAlignment.Left)), ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Device_CloseTools, close, 22, 11, "TextMuted").Id("fd.device.tools.close"))).With(g => { g.Height = 36; g.Padding = new Thickness(12, 0, 12, 0); });
        Content = Kit.Stack(0, ("Auto", head), ("Auto", Kit.Rule("Border")), ("*", new ScrollViewer { HorizontalScrollMode = ScrollMode.Disabled, Content = Kit.Column(0, body, log) }));
        this.Named(Texts.Device_ToolsTitle, "fd.device.tools");
        this.While(() => { open.Changed += Draw; Draw(); }, () => open.Changed -= Draw);
        Motion.Every(this, TimeSpan.FromSeconds(3), () => _ = open.LoadAsync(false));
    }

    private static Border Section(string title, params UIElement?[] rows) => new() { Padding = new Thickness(12, 10, 12, 10), BorderBrush = Tokens.Brush("Border"), BorderThickness = new Thickness(0, 0, 0, 1), Child = Kit.Column(8, [Kit.Text(title, 12, "TextMuted", FontWeights.Medium).Heading(2), .. rows]) };
    private static Grid Row(string label, FrameworkElement control) => Kit.Line(12, ("*", Kit.Text(label, 12, "TextMuted")), ("Auto", control)).With(g => g.MinHeight = 28);

    private static TextBox Field(string value, string placeholder, Action<string> set, string id) => Fields.Text(value, placeholder, double.NaN, true, 26).With(b => { b.FontSize = 12; b.CornerRadius = new CornerRadius(6); b.Padding = new Thickness(8, 3, 4, 0); b.TextChanged += (_, _) => set(b.Text); }).Id("fd.device.tools." + id);

    private SoftButton Small(string title, Action run, string id, bool on = true, bool ghost = false) => DeviceSurface.Set(DeviceSurface.Outline(title, run, "fd.device.tools." + id, small: true, ghost: ghost), on && !open.Pending);

    /// <summary>A field and what it does; empty again once it worked.</summary>
    private Grid Form(string value, string placeholder, string title, string id, Action<string> set, Func<string, DeviceAction> action, bool on = true)
    {
        var field = Field(value, placeholder, set, id).With(f => f.IsEnabled = on);
        async void Go()
        {
            var text = field.Text.Trim();
            if (text.Length > 0 && await open.ActAsync(action(text))) { set(""); drawn = ""; Draw(); }
        }
        var button = Small(title, Go, id + ".go", on && value.Trim().Length > 0);
        field.TextChanged += (_, _) => DeviceSurface.Set(button, on && !open.Pending && field.Text.Trim().Length > 0);
        field.KeyDown += (_, e) => { if (e.Key == VirtualKey.Enter) { e.Handled = true; Go(); } };
        return Kit.Line(6, ("*", field), ("Auto", button));
    }

    private SoftButton Select(IReadOnlyList<DeviceChoice> options, string? value, string placeholder, double width, Action<string> set, string label, string id, bool on = true)
    {
        var face = options.FirstOrDefault(o => o.id == value)?.label ?? placeholder;
        SoftButton? b = null;
        b = new SoftButton { Width = width, MinHeight = 24, Padding = new Thickness(8, 0, 6, 0), CornerRadius = new CornerRadius(6), HorizontalContentAlignment = HorizontalAlignment.Stretch, Content = Kit.Line(4, ("*", Kit.Text(face, 12)), ("Auto", Kit.Icon(AppIcon.UpDown, 11, "TextMuted"))) }.Colors("CardBg", "Fg06", "CardBorder")
            .Does(() => Activity.ShowMenu(b!, [.. options.Select(o => new ActivityMenuItem(o.id, o.label) { Checked = o.id == value, Run = () => { if (o.id != value) set(o.id); } })], true)).Named($"{label}, {face}", "fd.device.tools." + id);
        return DeviceSurface.Set(b, on && !open.Pending);
    }

    private ToggleSwitch Switch(bool? value, string label, Func<bool, DeviceAction> action) => Fields.Switch(value ?? false, v => _ = open.ActAsync(action(v)), label).With(s => s.IsEnabled = value is not null && !open.Pending);

    private void Draw()
    {
        ring.Shown(open.Pending);
        Log();
        var d = open.Detail;
        var now = $"{d}|{open.Pending}|{permission}";
        if (now == drawn) return;
        drawn = now;
        var front = d?.foregroundApp;
        var choices = Rust.DeviceToolChoices();
        void Do(DeviceAction a) => _ = open.ActAsync(a);
        void Again() { drawn = ""; Draw(); }

        var lat = Field(latitude, Texts.Device_Latitude, v => latitude = v, "latitude");
        var lon = Field(longitude, Texts.Device_Longitude, v => longitude = v, "longitude");
        var set = Small(Texts.Device_Set, () => { if (Rust.DeviceLocationInput(latitude, longitude) is { } a) Do(a); }, "location.set", Rust.DeviceLocationInput(latitude, longitude) is not null);
        foreach (var f in new[] { lat, lon }) f.TextChanged += (_, _) => DeviceSurface.Set(set, !open.Pending && Rust.DeviceLocationInput(lat.Text, lon.Text) is not null);

        var who = Field(app, front ?? Texts.Device_AppId, v => app = v, "permission.app");
        SoftButton Decide(string title, DevicePermissionDecision decision, bool ghost = false) => Small(title, () => { if (Rust.DevicePermissionApp(app, front) is { } a) Do(new DeviceAction.SetPermission(a, permission, decision)); }, "permission." + decision, Rust.DevicePermissionApp(app, front) is not null, ghost);
        SoftButton[] verdicts = [Decide(Texts.Device_Grant, DevicePermissionDecision.Grant), Decide(Texts.Device_Revoke, DevicePermissionDecision.Revoke), Decide(Texts.Device_Reset, DevicePermissionDecision.Reset, true)];
        who.TextChanged += (_, _) => { foreach (var b in verdicts) DeviceSurface.Set(b, !open.Pending && Rust.DevicePermissionApp(who.Text, front) is not null); };

        var look = new Segmented([("light", Texts.Device_LightOption), ("dark", Texts.Device_DarkOption)], d?.appearance ?? "", v => Do(new DeviceAction.SetAppearance(v)), Texts.Device_Appearance).With(s => { s.IsEnabled = d?.appearance is not null && !open.Pending; s.Opacity = s.IsEnabled ? 1 : 0.5; });
        body.Content = Kit.Column(0, d is null ? Kit.Row(8, new ProgressRing { Width = 12, Height = 12, MinWidth = 0, MinHeight = 0 }, Kit.Text(Texts.Device_Reading, 12, "TextMuted")).Pad(12, 12, 12, 12) : null,
            Section(Texts.Device_App, Row(Texts.Device_Foreground, Kit.Text(front ?? "-", 12, mono: true).With(t => t.MaxWidth = 170).Tip(front ?? "")),
                front is null ? null : Kit.Row(6, Small(Texts.Device_Terminate, () => Do(new DeviceAction.TerminateApp(front)), "terminate"), Small(Texts.Device_Relaunch, () => Do(new DeviceAction.LaunchApp(front, true)), "relaunch")),
                Form(url, Texts.Device_Url, Texts.Device_OpenUrl, "url", v => url = v, t => new DeviceAction.OpenUrl(t)), Form(package, Texts.Device_Package, Texts.Device_Launch, "package", v => package = v, t => new DeviceAction.LaunchApp(t, false))),
            Section(Texts.Device_Settings, Row(Texts.Device_Appearance, look), Row(Texts.Device_TextSizeRow, Select(choices.textSizes, d?.textSize, Texts.Device_Unknown, 140, v => Do(new DeviceAction.SetTextSize(v)), Texts.Device_TextSizeRow, "textSize", d?.textSize is not null)),
                Row(Texts.Device_Filter, Select([new("none", Texts.Device_FilterNone)], null, Texts.Device_Unknown, 140, _ => { }, Texts.Device_Filter, "filter", false)),
                Row(Texts.Device_Motion, Switch(d?.reduceMotion, Texts.Device_Motion, v => new DeviceAction.SetReduceMotion(v))), Row(Texts.Device_Contrast, Switch(d?.increaseContrast, Texts.Device_Contrast, v => new DeviceAction.SetIncreaseContrast(v)))),
            Section(Texts.Device_Accessibility, Row(Texts.Device_Frames, Switch(null, Texts.Device_Frames, _ => new DeviceAction.ClearLocation()))),
            Section(Texts.Device_Location, Kit.Line(6, ("*", lat), ("*", lon)), Kit.Row(6, Select([.. choices.locations.Select((l, i) => new DeviceChoice(i.ToString(), l.name))], null, Texts.Device_Preset, 110, v =>
            {
                var l = choices.locations[int.Parse(v)];
                (latitude, longitude) = (l.latitude.ToString(CultureInfo.InvariantCulture), l.longitude.ToString(CultureInfo.InvariantCulture));
                Again();
                Do(new DeviceAction.SetLocation(l.latitude, l.longitude));
            }, Texts.Device_Location, "location.preset"), set, Small(Texts.Device_Clear, () => { (latitude, longitude) = ("", ""); Again(); Do(new DeviceAction.ClearLocation()); }, "location.clear", ghost: true))),
            Section(Texts.Device_Permissions, who, Select([.. choices.permissions.Where(p => OnAndroid.Contains(p.id))], permission, "", 130, v => { permission = v; Again(); }, Texts.Device_Permission, "permission").With(b => b.HorizontalAlignment = HorizontalAlignment.Left), Kit.Row(6, verdicts)),
            Section(Texts.Device_Push, Form(alert, Texts.Device_Alert, Texts.Device_Send, "push", v => alert = v, t => new DeviceAction.SendPush(front!, t), front is not null), front is null ? Kit.Text(Texts.Device_OpenFirst, 12, "TextMuted") : null));
    }

    private string shownLog = "";

    private void Log()
    {
        var now = $"{logOpen}{open.Events.Count}{open.Events.LastOrDefault()?.id}";
        if (now == shownLog) return;
        shownLog = now;
        var chevron = Kit.Icon(logOpen ? AppIcon.Collapse : AppIcon.Expand, 11, "TextMuted");
        var head = SoftButton.OfRow(Kit.Line(6, ("*", Kit.Text(Texts.Device_Log, 12, "TextMuted", FontWeights.Medium)), ("Auto", chevron)), () => { logOpen = !logOpen; Log(); }, 34, 0).With(b => b.Padding = new Thickness(12, 0, 12, 0)).Named(Texts.Device_Log, "fd.device.tools.log").State(logOpen ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
        var column = Kit.Column(0, head, Kit.Rule("Border"));
        if (logOpen)
        {
            var lines = Kit.Column(2).Pad(12, 8, 12, 8);
            if (open.Events.Count == 0) lines.Children.Add(Kit.Text(Texts.Device_NoEvents, 11, "TextMuted", mono: true));
            foreach (var e in open.Events.Reverse()) lines.Children.Add(Kit.Line(8, ("Auto", Kit.Text(Chats.WallClock.Local(e.atMs).ToString("HH:mm:ss", CultureInfo.InvariantCulture), 11, "TextMuted", mono: true)), ("*", Kit.Text(e.summary, 11, e.ok ? "Text" : "Removed", mono: true).Tip(e.summary))));
            column.Children.Add(lines);
        }
        log.Content = column;
    }
}
