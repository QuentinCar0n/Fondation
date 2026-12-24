using System.Text.Json;
using Fondation.App.Controls;
using Fondation.App.Devices;
using Fondation.App.SettingsPages;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;

namespace Fondation.App.DeviceViews;

/// <summary>The surface Device (DeviceSurfaceView): its banners, then the setup, the open device, one that starts, or the list.</summary>
internal sealed partial class DeviceSurface : GroupView
{
    private readonly AppServices services;
    private readonly DevicesModel model;
    private readonly StackPanel banners = new();
    private readonly ContentControl body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch, IsTabStop = false };
    private readonly Dictionary<string, WallTile> tiles = [];
    private string shownBanners = "", shownBody = "?";
    private bool warningOpen, errorOpen, retrying;
    private CancellationTokenSource? follow;

    public DeviceSurface(AppServices services, DevicesModel model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        Content = Kit.Stack(0, ("Auto", banners), ("*", body)).With(g => g.Background = Tokens.Brush("Canvas"));
        this.Named(Texts.Device_Title, "fd.device");
        List<IDisposable> commands = [];
        this.While(() => { model.Changed += Draw; _ = model.FollowAsync((follow = new()).Token); Draw(); }, () => { model.Changed -= Draw; follow?.Cancel(); });
        Draw();
    }

    internal static SoftButton Outline(string title, Action click, string id, AppIcon icon = AppIcon.None, bool small = false, bool ghost = false) => new SoftButton
    {
        MinHeight = small ? 24 : 28, Padding = new Thickness(small ? 8 : 12, 0, small ? 8 : 12, 0), CornerRadius = new CornerRadius(6),
        Content = Kit.Row(5, icon == AppIcon.None ? null : Kit.Icon(icon, small ? 11 : 13, "Text"), Kit.Text(title, small ? 12 : 13.5, "Text", FontWeights.Medium)),
    }.Colors(ghost ? null : "CardBg", "Fg06", ghost ? null : "CardBorder").Does(click).Named(title, id);

    internal static SoftButton Set(SoftButton b, bool on) { (b.IsEnabled, b.Opacity) = (on, on ? 1 : 0.5); return b; }

    private void Draw()
    {
        if (!model.Available || model.View is not { } v || model.Panel is not { } panel)
        {
            if (shownBody == "off") return;
            shownBody = "off";
            banners.Children.Clear();
            body.Content = new EmptyState(Texts.Device_Unavailable, icon: AppIcon.Device, titleSize: 14).Id("fd.device.unavailable");
            return;
        }
        Banners(v, panel);
        // What the stage is made of; the pictures and the log refresh inside.
        var state = v.stage switch
        {
            DevicePanelStage.Open o => "open:" + o.device.id + string.Join(',', Rust.RunningDevices(v.devices).Select(d => d.id)) + (v.toolsText is null),
            DevicePanelStage.Setup s => "setup:" + JsonSerializer.Serialize(s.setup),
            DevicePanelStage.Opening p => $"opening:{p.title}{p.detail}{p.text}",
            _ => "list:" + JsonSerializer.Serialize(new { v.devices, v.busy, v.hosts, v.empty, v.canRefresh, v.offersStopAll, v.canStopAll }),
        };
        if (state == shownBody) return;
        shownBody = state;
        body.Content = v.stage switch
        {
            DevicePanelStage.Open o => new DeviceOpenPage(services, model, o.device, Rust.RunningDevices(v.devices)),
            DevicePanelStage.Setup s => new DeviceSetup(services, panel, s.setup),
            DevicePanelStage.Opening p => Opening(p, panel),
            _ => List(v, panel),
        };
    }

    // The banners

    private void Banners(DevicePanelView v, DevicePanel panel)
    {
        var now = JsonSerializer.Serialize(new { v.toolsText, v.installingTools, v.warning, v.starting, v.error, warningOpen, errorOpen, retrying });
        if (now == shownBanners) return;
        shownBanners = now;
        banners.Children.Clear();
        SoftButton Link(string title, string tip, Action run, string id, string ink = "Text") => new SoftButton { MinHeight = 22, Padding = new Thickness(5, 0, 5, 0), Content = Kit.Text(title, 12, ink, FontWeights.Medium) }.Does(run).Tip(tip).Named(title, "fd.device." + id);
        static Border Line(UIElement content, double high) => new() { Child = content, Padding = new Thickness(12, high, 12, high), BorderBrush = Tokens.Brush("Border"), BorderThickness = new Thickness(0, 0, 0, 1) };
        static Border Raw(string text) => Kit.Box(new ScrollViewer { MaxHeight = 128, Content = Kit.Text(text, 11.5, "TextMuted", wrap: true, mono: true).With(t => t.IsTextSelectionEnabled = true) }, "CardBg", "CardBorder", 8, new Thickness(10)).Pad(8, 8, 8, 8);
        if (v.toolsText is { } tools)
            banners.Children.Add(Line(Kit.Line(8, ("Auto", Kit.Icon(AppIcon.Target, 12, "TextMuted")), ("*", Kit.Text(tools, 12, "TextMuted", wrap: true).With(t => t.MaxLines = 2)),
                ("Auto", Link(v.installingTools ? Texts.Device_Installing : Texts.Device_Install, Texts.Device_InstallTip, () => _ = panel.InstallTools(), "install").With(b => b.IsEnabled = !v.installingTools))), 5));
        if (v.warning is { } warning)
        {
            banners.Children.Add(Line(Kit.Line(8, ("Auto", Kit.Icon(AppIcon.Warning, 12, "Amber")), ("*", Kit.Text(Texts.Device_Warning, 12, "TextMuted", wrap: true)),
                ("Auto", Link(retrying ? Texts.Device_Retrying : Texts.Device_Retry, Texts.Device_RetryTip, () => _ = RetryAsync(panel), "retry").With(b => b.IsEnabled = !retrying)), ("Auto", Link(Texts.Device_Details, Texts.Device_DetailsTip, () => { warningOpen = !warningOpen; Draw(); }, "warning.details")),
                ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Device_DismissWarning, () => { warningOpen = false; panel.DismissWarning(); }, 20, 11, "TextMuted"))), 5));
            if (warningOpen) banners.Children.Add(Raw(warning));
        }
        if (v.starting is { } starting) banners.Children.Add(Line(Kit.Text(starting, 12, "TextMuted", wrap: true), 8));
        if (v.error is { } error)
        {
            var line = Line(Kit.Line(8, ("Auto", Kit.Icon(AppIcon.FailedCircle, 12, "Removed")), ("*", Kit.Text(DevicesModel.Words(error.text), 12, "Removed", wrap: true).Id("fd.panel.device.errorBanner")),
                ("Auto", error.details is null ? null : Link(errorOpen ? Texts.Device_HideDetails : Texts.Device_Details, Texts.Device_ErrorTip, () => { errorOpen = !errorOpen; Draw(); }, "error.details", "Removed")),
                ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Device_DismissError, () => { errorOpen = false; panel.DismissError(); }, 20, 11, "Removed").Id("fd.device.error.dismiss"))), 8);
            line.Background = Tokens.Brush("Removed", 0.05);
            banners.Children.Add(line);
            if (errorOpen && error.details is { } raw) banners.Children.Add(Raw(raw));
        }
    }

    private async Task RetryAsync(DevicePanel panel)
    {
        retrying = true;
        Draw();
        await panel.Refresh();
        retrying = false;
        Draw();
    }

    // The list

    private ScrollViewer List(DevicePanelView v, DevicePanel panel)
    {
        var column = new StackPanel { Spacing = 14, Padding = new Thickness(26, 0, 26, 24) };
        var live = Rust.RunningDevices(v.devices);
        if (v.empty is { } empty) column.Children.Add(Empty(empty));
        else
        {
            if (live.Count > 0) column.Children.Add(Wall(live, panel).Pad(0, 24, 0, 0));
            column.Children.Add(Kit.Line(8, ("*", Kit.Row(6, Kit.Icon(AppIcon.Device, 15, "Text"), Kit.Text(Texts.Device_List, 14).Heading(2))),
                ("Auto", Kit.Row(5, Kit.Icon(AppIcon.Desktop, 13, "TextMuted"), Kit.Text(Texts.Device_ThisMachine, 12, "TextMuted")).Tip(Texts.Device_Host).Named($"{Texts.Device_Host}: {Texts.Device_ThisMachine}"))).Pad(0, live.Count > 0 ? 8 : 33, 0, 0));
            var rows = new StackPanel();
            foreach (var d in v.devices)
            {
                if (rows.Children.Count > 0) rows.Children.Add(Kit.Rule("Divider"));
                rows.Children.Add(Row(d, v.busy.Contains(d.id), panel));
            }
            column.Children.Add(Kit.Box(rows, "CardBg", "Divider", 10).Id("fd.panel.device.list"));
        }
        if (v.hosts.Count > 0) column.Children.Add(new RemoteDeviceList(v.hosts, host => _ = panel.RefreshHosts(true)));
        if (v.canRefresh)
        {
            column.Children.Add(Kit.Row(8, Outline(Texts.Device_Refresh, () => { _ = panel.Refresh(); _ = panel.RefreshHosts(true); }, "fd.panel.device.refresh"), Outline(Texts.Device_SetUp, panel.ShowSetup, "fd.device.setup", ghost: true),
                v.offersStopAll ? Set(Outline(Texts.Device_StopAll, () => _ = panel.StopDevices([.. live.Select(d => d.id)]), "fd.device.stopAll"), v.canStopAll) : null).With(r => r.HorizontalAlignment = v.empty is null ? HorizontalAlignment.Left : HorizontalAlignment.Center));
        }
        return new ScrollViewer { Content = column, HorizontalScrollMode = ScrollMode.Disabled };
    }

    private static StackPanel Empty(DevicePanelEmpty e)
    {
        var column = Kit.Column(8, e.loading ? new ProgressRing { Width = 18, Height = 18, MinWidth = 0, MinHeight = 0 } : Kit.Icon(e.failed ? AppIcon.Warning : AppIcon.Device, 22, e.failed ? "Amber" : "TextMuted"),
            Kit.Text(DevicesModel.Words(e.title), 13, e.loading ? "TextMuted" : "TextStrong", FontWeights.Medium, wrap: true), e.text is { } t ? Kit.Text(DevicesModel.Words(t), 12, "TextMuted", wrap: true).With(x => { x.MaxWidth = 300; x.TextAlignment = TextAlignment.Center; }) : null);
        foreach (var c in column.Children.Cast<FrameworkElement>()) c.HorizontalAlignment = HorizontalAlignment.Center;
        return column.Pad(0, 80, 0, 0);
    }

    private static Grid Row(DeviceInfo d, bool busy, DevicePanel panel)
    {
        var on = d.state == "Booted";
        SoftButton? stop = null;
        if (on)
        {
            stop = new SoftButton { Width = 28, Height = 28, CornerRadius = new CornerRadius(6), Content = busy ? new ProgressRing { Width = 12, Height = 12, MinWidth = 0, MinHeight = 0 } : Kit.Icon(AppIcon.Stop, 13, "Text") }
                .Colors(null, "Fg06", "CardBorder").Does(() => _ = panel.StopDevices([d.id])).Tip(Texts.Device_Stop).Named(Texts.Device_StopName.Fill(("name", d.name)), "fd.device.stop");
            stop.IsEnabled = !busy;
        }
        var go = Outline(on ? Texts.Device_Open : Texts.Device_Start, () => { if (on) panel.OpenDevice(d.id); else _ = panel.StartDevice(d.id); }, on ? "fd.panel.device.open" : "fd.panel.device.start", on ? AppIcon.UpRight : AppIcon.Play);
        AutomationProperties.SetName(Set(go, !busy), (on ? Texts.Device_OpenName : Texts.Device_StartName).Fill(("name", d.name)));
        return Kit.Line(12, ("Auto", Kit.Box(Kit.Icon(AppIcon.Device, 15, "TextMuted"), border: "CardBorder", radius: 6).With(b => b.Width = b.Height = 30)),
            ("*", Kit.Column(2, Kit.Text(d.name, 14, "TextStrong"), Kit.Text(Texts.Device_Row.Fill(("runtime", d.runtime), ("state", on ? Texts.Device_Running : Texts.Device_Stopped)), 12, "TextMuted")).With(c => c.VerticalAlignment = VerticalAlignment.Center)),
            ("Auto", stop), ("Auto", go)).With(g => { g.MinHeight = 60; g.Padding = new Thickness(14, 0, 14, 0); });
    }

    private static StackPanel Opening(DevicePanelStage.Opening p, DevicePanel panel)
    {
        var column = Kit.Column(10, new ProgressRing { Width = 18, Height = 18, MinWidth = 0, MinHeight = 0 }, Kit.Text(p.title, 14, "TextStrong", FontWeights.Medium), p.detail is { } d ? Kit.Text(d, 12, "TextMuted") : null, Kit.Text(p.text, 12, "TextMuted"),
            Outline(Texts.Device_Back, () => panel.OpenDevice(null), "fd.device.back", small: true, ghost: true));
        foreach (var c in column.Children.Cast<FrameworkElement>()) c.HorizontalAlignment = HorizontalAlignment.Center;
        column.VerticalAlignment = VerticalAlignment.Center;
        return column;
    }

    // The wall: the live devices

    private StackPanel Wall(List<DeviceInfo> live, DevicePanel panel)
    {
        foreach (var gone in tiles.Keys.Where(id => live.TrueForAll(d => d.id != id)).ToList()) tiles.Remove(gone);
        var grid = new TileGrid(Rust.DeviceTileWidth((uint)live.Count));
        foreach (var d in live)
        {
            // The same tile as before: its picture goes on.
            if (!tiles.TryGetValue(d.id, out var tile)) tiles[d.id] = tile = new WallTile(model, d, () => panel.OpenDevice(d.id));
            if (tile.Parent is Panel before) before.Children.Remove(tile);
            grid.Children.Add(tile);
        }
        return Kit.Column(10, Kit.Line(8, ("Auto", new Ellipse { Width = 7, Height = 7, Fill = Tokens.Brush("Done") }), ("Auto", Kit.Text(Texts.Device_Live, 14).Heading(2)), ("*", Kit.Text(live.Count.ToString(), 12, "TextMuted").Digits()), ("Auto", Kit.Text(Texts.Device_LiveHint, 12, "TextMuted"))), grid)
            .Named(Texts.Device_Live, "fd.device.wall");
    }

    /// <summary>Columns of a least width, at most 280 wide each.</summary>
    private sealed partial class TileGrid(double least) : Panel
    {
        private const double Across = 14, Down = 16, Most = 280;
        private (int Columns, double Width) Fit(double width)
        {
            var n = Math.Max(1, (int)((width + Across) / (least + Across)));
            return (n, Math.Min(Most, (width - Across * (n - 1)) / n));
        }

        protected override Windows.Foundation.Size MeasureOverride(Windows.Foundation.Size room)
        {
            var (n, w) = Fit(double.IsInfinity(room.Width) ? 600 : room.Width);
            foreach (var c in Children) c.Measure(new(w, double.PositiveInfinity));
            return new(double.IsInfinity(room.Width) ? 600 : room.Width, Children.Chunk(n).Sum(r => r.Max(c => c.DesiredSize.Height) + Down) - (Children.Count > 0 ? Down : 0));
        }

        protected override Windows.Foundation.Size ArrangeOverride(Windows.Foundation.Size final)
        {
            var (n, w) = Fit(final.Width);
            var y = 0.0;
            foreach (var row in Children.Chunk(n))
            {
                for (var i = 0; i < row.Length; i++) row[i].Arrange(new(i * (w + Across), y, w, row[i].DesiredSize.Height));
                y += row.Max(c => c.DesiredSize.Height) + Down;
            }
            return final;
        }
    }
}

/// <summary>A live device on the wall: its picture, what runs on it, the last thing done (DeviceWallTile).</summary>
internal sealed partial class WallTile : UserControl
{
    public WallTile(DevicesModel model, DeviceInfo d, Action open)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var picture = new DevicePicture(model, d, DeviceProfile.Tile);
        var frame = new Border { CornerRadius = new CornerRadius(14), Background = Tokens.Fixed(0x0F0F0F), BorderBrush = Tokens.Brush("CardBorder"), BorderThickness = new Thickness(1), Child = picture };
        void Fit() => frame.Height = frame.ActualWidth / (picture.Size is { Height: > 0 } s ? s.Width / s.Height : 0.46);
        frame.SizeChanged += (_, e) => { if (e.PreviousSize.Width != e.NewSize.Width) Fit(); };
        picture.Changed += Fit;
        var line = Kit.Text("", 11, "TextMuted").Digits();
        var last = Kit.Text("", 11, "TextDim").Shown(false);
        var button = new SoftButton { HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch, CornerRadius = new CornerRadius(14), Content = Kit.Column(7, frame, Kit.Column(2, Kit.Row(5, Kit.Icon(AppIcon.Device, 11, "TextStrong"), Kit.Text(d.name, 13, "TextStrong", FontWeights.Medium)), line, last).Pad(2, 0, 2, 0)) }
            .Colors(null, "Fg04").Does(open).Tip(Texts.Device_OpenName.Fill(("name", d.name))).Named(Texts.Device_OpenName.Fill(("name", d.name)), "fd.device.tile");
        button.PointerEntered += (_, _) => { frame.BorderBrush = Tokens.Brush("Accent"); frame.BorderThickness = new Thickness(2); };
        button.PointerExited += (_, _) => { frame.BorderBrush = Tokens.Brush("CardBorder"); frame.BorderThickness = new Thickness(1); };
        Content = button;
        void Say(DeviceDetail? detail)
        {
            line.Text = Rust.DeviceStatusLine(d.runtime, detail?.foregroundApp, null);
            AutomationProperties.SetItemStatus(button, line.Text);
        }
        Say(null);
        async Task ReadAsync()
        {
            if (model.Client is not { } client) return;
            if (await client.DeviceDetail(d.id) is { } detail) Say(detail);
            if (await client.DeviceEvents(d.id) is { Count: > 0 } events)
            {
                last.Shown(true).Text = events[^1].summary;
                last.Foreground = Tokens.Brush(events[^1].ok ? "TextDim" : "Removed");
            }
        }
        this.While(() => _ = ReadAsync(), () => { });
        Motion.Every(this, TimeSpan.FromSeconds(10), () => _ = ReadAsync());
    }
}

/// <summary>"Set up devices" (DeviceSetupView): what runs, whether devices answer, what agents may do.</summary>
internal sealed partial class DeviceSetup : UserControl
{
    private const string Access = "devices.agent_access";

    public DeviceSetup(AppServices services, DevicePanel panel, DeviceSetupView v)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        static string W(string t) => DevicesModel.Words(t);
        var chips = Kit.Row(6, [.. v.steps.Select((s, i) => new Border { MinHeight = 22, CornerRadius = new CornerRadius(11), Padding = new Thickness(9, 0, 9, 0), Background = i == v.step ? Tokens.Brush("Pill") : null, Child = Kit.Text(W(s), 11.5, i == v.step ? "TextStrong" : "TextMuted", i == v.step ? FontWeights.SemiBold : FontWeights.Normal) })]);
        var card = Kit.Column(10, Kit.Text(W(v.steps[(int)v.step]), 13.5, "TextStrong", FontWeights.Medium).Heading(2));
        if (v.step == 2) card.Children.Add(Agents(services, W(v.text), v.notes));
        else
        {
            card.Children.Add(Kit.Text(W(v.text), 12.5, "TextMuted", wrap: true));
            var ready = v.check == DeviceCheck.Ready;
            var busy = v.check == DeviceCheck.Working;
            card.Children.Add(Kit.Row(8, v.button is { } b ? DeviceSurface.Set(DeviceSurface.Outline(W(b), () => _ = panel.CheckSetup(), "fd.device.setup.check", small: true), !busy) : null,
                v.status is not { } said ? null : Kit.Row(5, busy ? new ProgressRing { Width = 12, Height = 12, MinWidth = 0, MinHeight = 0 } : Kit.Icon(ready ? AppIcon.CheckCircle : AppIcon.FailedCircle, 13, ready ? "Done" : "Removed"), Kit.Text(W(said), 12, "TextMuted"))));
            foreach (var n in v.notes) card.Children.Add(Kit.Text(W(n), 12, ready ? "Text" : "TextMuted", wrap: true));
        }
        var next = v.step < 2 ? DeviceSurface.Set(DeviceSurface.Outline(Texts.Device_Continue, () => panel.SetupStep(v.step + 1), "fd.device.setup.continue", small: true), v.canContinue)
            : DeviceSurface.Outline(Texts.Device_Done, () => { try { panel.FinishSetup(); } catch (StateException e) { services.Log($"devices: {e.GetType().Name}"); } }, "fd.device.setup.done", small: true);
        Content = new ScrollViewer
        {
            HorizontalScrollMode = ScrollMode.Disabled,
            Content = Kit.Column(16, Kit.Column(4, Kit.Text(Texts.Device_SetUp, 16, "TextStrong", FontWeights.SemiBold).Heading(1), Kit.Text(Texts.Device_SetupDetail, 12.5, "TextMuted", wrap: true)), chips, Kit.Box(card, "CardBg", "CardBorder", 10, new Thickness(14)),
                Kit.Line(8, ("Auto", v.step > 0 ? DeviceSurface.Outline(Texts.Device_SetupBack, () => panel.SetupStep(v.step - 1), "fd.device.setup.back", small: true, ghost: true) : null), ("*", new Border()), ("Auto", next))).Pad(26, 28, 26, 24),
        };
    }

    private static StackPanel Agents(AppServices services, string text, List<string> notes)
    {
        var ready = Kit.Row(5, Kit.Icon(AppIcon.CheckCircle, 13, "Done"), Kit.Text(Texts.Device_Ready, 12, "TextMuted")).Shown(false);
        var detail = Kit.Text(text, 11.5, "TextMuted", wrap: true);
        var place = new Border();
        async Task Load()
        {
            var on = (await services.Data.ReadAsync(Access)).Json != "false";
            ready.Shown(on);
            place.Child = Fields.Switch(on, async v =>
            {
                detail.Text = Texts.Device_Updating;
                ready.Shown(false);
                await services.Data.WriteAsync(Access, v ? "true" : "false");
                services.Prefs.Set(Settings.DeviceSync.AccessPref, v);
                detail.Text = text;
                ready.Shown(v);
            }, Texts.Device_Allow).Id("fd.device.setup.agents");
        }
        _ = Load();
        return Kit.Column(10, Kit.Line(12, ("*", Kit.Column(2, [Kit.Text(Texts.Device_Allow, 12.5), detail, .. notes.Select(n => Kit.Text(n, 11.5, "TextDim", wrap: true))])), ("Auto", place)), ready);
    }
}
