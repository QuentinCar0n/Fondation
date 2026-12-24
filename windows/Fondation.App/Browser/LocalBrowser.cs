using Fondation.App.Browser;
using Fondation.App.Controls;
using Fondation.App.Platform;
using Fondation.App.Theme;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;
using Windows.System;
using Path = System.IO.Path;

namespace Fondation.App.BrowserViews;

/// <summary>The browser of this PC (BrowserPreviewView): address bar, find, device toolbar, page or what was used lately, cards at the bottom.</summary>
internal sealed partial class LocalBrowser : GroupView
{
    private readonly AppServices services;
    private readonly BrowserModel model;
    private readonly WebPage page;
    private readonly FloatingBrowser floating;
    private readonly TextBox address;
    private readonly SoftButton back, forward, refresh, outside, badge, take, floats, menu;
    private readonly Border findBar = new(), deviceBar = new();
    private readonly Grid stage = new() { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    private readonly Grid room = new();
    private readonly Canvas ink = new();
    private readonly Border drawing, failure = new(), empty = new(), card = new() { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Bottom, Margin = new Thickness(0, 0, 0, 14) };
    private readonly SoftButton undo, clear;
    private readonly FrameworkElement handle;
    private TextBox? find;
    private TextBlock? missed;
    private string shownEmpty = "?", shownCard = "", shownDevice = "", shownFailure = "";
    private bool details;
    private List<IDisposable> commands = [];

    public LocalBrowser(AppServices services, BrowserModel model, WebProfiles profiles, FloatingBrowser floating)
    {
        (this.services, this.model, this.floating) = (services, model, floating);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        page = new WebPage(services, profiles) { Drawing = () => model.Annotating && model.Drawing.canClear ? ink : null };

        string Key(string text, string command) => services.Keys.WithHint(text, command);
        back = Bar(AppIcon.GoBack, Texts.Browser_Back, () => model.Go(-1), "back");
        forward = Bar(AppIcon.GoForward, Texts.Browser_Forward, () => model.Go(1), "forward");
        refresh = Bar(AppIcon.Refresh, Key(Texts.Browser_Refresh, "preview.refresh"), () => model.Reload(), "refresh");
        outside = Bar(AppIcon.Open, Texts.Browser_OpenSystem, model.OpenOutside, "outside");
        address = Address(() => model.Navigate(address!.Text), () => { address!.Text = model.Url ?? ""; Focus(FocusState.Programmatic); });
        badge = new SoftButton { MinHeight = 20, Padding = new Thickness(5, 0, 5, 0), CornerRadius = new CornerRadius(5) }.Colors("Pill", "Fg06").Does(model.ResetZoom).Tip(Key(Texts.Browser_ResetZoom, "preview.resetZoom")).Named(Texts.Browser_ResetZoom, "fd.browser.zoom");
        take = Bar(AppIcon.Keyboard, Texts.Browser_TakeControl, () => page.TakeKeyboard(!page.HasKeyboard), "take");
        floats = Bar(AppIcon.Layers, Texts.Browser_Float, () => { if (model.Url is { } u) floating.Toggle(u); }, "float");
        menu = Bar(AppIcon.More, Texts.Browser_Menu, () => { }, "menu");
        menu.Does(() => Activity.ShowMenu(menu, Menu(), true));
        var bar = Kit.Line(4, ("Auto", Kit.Row(2, back, forward, refresh)), ("*", Kit.Line(4, ("*", address), ("Auto", outside))), ("Auto", badge), ("Auto", take), ("Auto", floats), ("Auto", menu)).With(g => { g.Height = 40; g.Padding = new Thickness(8, 0, 8, 0); });

        // The drawing lies over the page and takes the mouse from it.
        undo = Bar(AppIcon.Reset, Texts.Browser_Undo, () => { model.UndoStroke(); Ink(); }, "undo");
        clear = Bar(AppIcon.Delete, Texts.Browser_ClearDrawing, () => { model.ClearDrawing(); Ink(); }, "clearDrawing");
        var tools = Kit.Box(Kit.Row(2, Kit.Text(Texts.Browser_Draw, 12, "TextMuted").Pad(6, 0, 6, 0), undo, clear, Bar(AppIcon.Camera, Texts.Browser_CopyDrawing, () => _ = model.ScreenshotAsync(), "copyDrawing"),
            Bar(AppIcon.Check, Texts.Browser_Done, () => model.Annotate(false), "drawn")), "ComposerBg", "Border", 8, new Thickness(4)).With(b => { b.HorizontalAlignment = HorizontalAlignment.Center; b.VerticalAlignment = VerticalAlignment.Top; b.Margin = new Thickness(0, 8, 0, 0); });
        var sheet = new Grid { Background = Tokens.Clear, Children = { ink } };
        ink.IsHitTestVisible = false;
        var down = false;
        void Draw(Microsoft.UI.Xaml.Input.PointerRoutedEventArgs e, bool begins)
        {
            var p = e.GetCurrentPoint(ink).Position;
            model.Draw(p.X, p.Y, begins);
            Ink();
            e.Handled = true;
        }
        sheet.PointerPressed += (_, e) => { down = sheet.CapturePointer(e.Pointer); Draw(e, true); };
        sheet.PointerMoved += (_, e) => { if (down) Draw(e, false); };
        sheet.PointerReleased += (_, e) => { down = false; sheet.ReleasePointerCapture(e.Pointer); };
        sheet.PointerCaptureLost += (_, _) => down = false;
        drawing = new Border { Child = new Grid { Children = { sheet, tools } } }.Named(Texts.Browser_Draw, "fd.browser.drawing");

        handle = Handle();
        stage.Children.Add(page);
        stage.Children.Add(drawing);
        stage.Children.Add(failure);
        stage.Children.Add(handle);
        room.Children.Add(stage);
        room.Children.Add(empty);
        room.Children.Add(card);
        room.SizeChanged += (_, _) => Fit();
        Content = Kit.Stack(0, ("Auto", bar), ("Auto", Kit.Rule("Border").With(r => r.Opacity = 0.6)), ("Auto", findBar), ("Auto", deviceBar), ("*", room)).With(g => g.Background = Tokens.Brush("Canvas"));
        this.Named(Texts.Panel_Preview, "fd.browser");

        page.Moved += (url, byLink) => model.Moved(url, byLink);
        page.Loaded_ += model.Loaded;
        page.Failed += model.Failed;
        page.Command += c => model.Run(c);
        page.Keyboard += _ => Take();
        KeyDown += (_, e) => { if (e.Key == VirtualKey.Escape && ChatViews.RowSurface.Down(VirtualKey.Shift)) { page.TakeKeyboard(false); e.Handled = true; } };
        void Covered(string _) => FrameworkElementAutomationPeer.FromElement(this)?.InvalidatePeer();
        this.While(() =>
        {
            model.Changed += Show;
            model.AddressAsked += FocusAddress;
            services.Shell.Overlays.Changed += Covered;
            var c = services.Commands;
            commands = [c.Flag("previewFocus", HasFocus)];
            model.Attach(page);
            Show();
            if (model.Url is null) _ = model.SearchServersAsync(OpenPorts.Read);
        }, () =>
        {
            model.Changed -= Show;
            model.AddressAsked -= FocusAddress;
            services.Shell.Overlays.Changed -= Covered;
            foreach (var c in commands) c.Dispose();
            model.Detach(page);
            page.Close();
        });
        Show();
    }

    /// <summary>
    /// A screen reader that has read the page finds nothing after it: the tree of the page does not lead back to the app.
    /// So the page comes last here, and is left out while a sheet lies over the window.
    /// </summary>
    protected override IList<AutomationPeer> Arrange(IList<AutomationPeer> held)
    {
        if (page.WebPeer is not { } web || !held.Contains(web)) return held;
        List<AutomationPeer> rest = [.. held.Where(p => p != web)];
        if (services.Shell.Overlays.Top is null) rest.Add(web);
        return rest;
    }

    private bool HasFocus()
    {
        if (page.HasKeyboard) return true;
        for (var at = XamlRoot is null ? null : Microsoft.UI.Xaml.Input.FocusManager.GetFocusedElement(XamlRoot) as DependencyObject; at is not null; at = VisualTreeHelper.GetParent(at)) if (at == this) return true;
        return false;
    }

    private void FocusAddress() { address.Focus(FocusState.Programmatic); address.SelectAll(); }

    /// <summary>A button of the bars: 24, its icon 13 on the Mac.</summary>
    internal static SoftButton Bar(AppIcon icon, string tip, Action click, string id) => SoftButton.OfIcon(icon, tip, click, 24, 14, "TextMuted").With(b => b.CornerRadius = new CornerRadius(6)).Id("fd.browser." + id);

    private static void Enable(SoftButton b, bool on) => (b.IsEnabled, b.Opacity) = (on, on ? 1 : 0.4);

    /// <summary>The field of the address: its fill shows only with the keyboard in it.</summary>
    internal static TextBox Address(Action go, Action leave)
    {
        var box = Fields.Text("", Texts.Browser_Address, double.NaN).With(b => { b.FontSize = 13; b.CornerRadius = new CornerRadius(7); b.Padding = new Thickness(8, 4, 8, 0); b.Background = Tokens.Clear; b.IsSpellCheckEnabled = false; }).Id("fd.browser.address");
        box.GotFocus += (_, _) => box.SelectAll();
        box.KeyDown += (_, e) =>
        {
            if (e.Key == VirtualKey.Enter) { e.Handled = true; go(); }
            else if (e.Key == VirtualKey.Escape && !ChatViews.RowSurface.Down(VirtualKey.Shift)) { e.Handled = true; leave(); }
        };
        return box;
    }

    private IReadOnlyList<ActivityMenuItem> Menu()
    {
        var on = model.Url is not null;
        return
        [
            new("annotate", model.Annotating ? Texts.Browser_CancelAnnotate : Texts.Browser_Annotate) { Run = () => { model.Annotate(!model.Annotating); Ink(); }, Disabled = !on },
            new("screenshot", Texts.Browser_Screenshot) { Run = () => _ = model.ScreenshotAsync(), Disabled = !on },
            new("record", model.Recording ? Texts.Browser_StopRecording : Texts.Browser_StartRecording) { Run = () => _ = model.ToggleRecordingAsync(), Disabled = !on && !model.Recording, SeparatorBefore = true },
            new("find", Texts.Browser_Find) { Run = model.OpenFind, SeparatorBefore = true, Value = services.Keys.Hint("preview.find") ?? "" },
            new("hard", Texts.Browser_HardReload) { Run = () => model.Reload(true) },
            new("zoom", Texts.Browser_Zoom) { Disabled = true, SeparatorBefore = true },
            new("zoomIn", Texts.Browser_ZoomIn) { Run = model.ZoomIn, Value = services.Keys.Hint("preview.zoomIn") ?? "" },
            new("zoomOut", Texts.Browser_ZoomOut) { Run = model.ZoomOut, Value = services.Keys.Hint("preview.zoomOut") ?? "" },
            new("zoomReset", Texts.Browser_ResetZoomTo.Fill(("n", model.ZoomPercent))) { Run = model.ResetZoom, Disabled = model.ZoomBadge is null },
            new("device", model.DeviceBar ? Texts.Browser_HideDevice : Texts.Browser_ShowDevice) { Run = () => model.ShowDeviceBar(!model.DeviceBar), SeparatorBefore = true },
            new("cookies", Texts.Browser_ClearCookies) { Run = () => _ = model.ClearAsync(true), SeparatorBefore = true, Disabled = !on },
            new("cache", Texts.Browser_ClearCache) { Run = () => _ = model.ClearAsync(false), Disabled = !on },
        ];
    }

    private string? shownUrl = "?";

    private void Show()
    {
        var on = model.Url is not null;
        Enable(back, model.CanGoBack);
        Enable(forward, model.CanGoForward);
        Enable(refresh, on);
        Enable(floats, on);
        outside.Shown(on);
        Take();
        if (shownUrl != model.Url) { shownUrl = model.Url; address.Text = model.Url ?? ""; if (on && address.FocusState != FocusState.Unfocused) Focus(FocusState.Programmatic); }
        badge.Shown(model.ZoomBadge is not null);
        badge.Content = Kit.Text(model.ZoomBadge ?? "", 11.5, "TextMuted", mono: true);
        Find();
        Fit();
        page.Shown(on);
        drawing.Shown(model.Annotating);
        if (!model.Annotating) ink.Children.Clear();
        Failure();
        Empty();
        Card();
    }

    private void Take()
    {
        var on = page.HasKeyboard;
        Enable(take, model.Url is not null);
        var tip = on ? Texts.Browser_ReleaseControl : Texts.Browser_TakeControl;
        take.Tip(tip).Named(tip);
        take.Background = on ? Tokens.Brush("Pill") : Tokens.Clear;
    }

    // Find

    private void Find()
    {
        if (!model.Finding) { findBar.Child = null; find = null; return; }
        if (find is null)
        {
            find = Fields.Text(model.FindText, Texts.Browser_Find, double.NaN, label: Texts.Browser_FindName).With(b => { b.FontSize = 12.5; b.Background = Tokens.Clear; }).Id("fd.browser.find");
            find.TextChanged += (_, _) => model.SetFindText(find.Text);
            find.KeyDown += (_, e) =>
            {
                if (e.Key == VirtualKey.Enter) { e.Handled = true; _ = model.FindAsync(ChatViews.RowSurface.Down(VirtualKey.Shift)); }
                else if (e.Key == VirtualKey.Escape) { e.Handled = true; model.CloseFind(); Focus(FocusState.Programmatic); }
            };
            missed = Kit.Text(Texts.Browser_NotFound, 11.5, "Removed").Id("fd.browser.notFound");
            AutomationProperties.SetLiveSetting(missed, AutomationLiveSetting.Polite);
            findBar.BorderBrush = Tokens.Brush("Border", 0.7);
            findBar.BorderThickness = new Thickness(0, 0, 0, 1);
            findBar.Child = Kit.Line(4, ("Auto", Kit.Icon(AppIcon.Search, 12, "TextMuted")), ("*", find), ("Auto", missed), ("Auto", Bar(AppIcon.ShowLess, Texts.Browser_Previous, () => _ = model.FindAsync(true), "findPrevious")),
                ("Auto", Bar(AppIcon.ShowMore, Texts.Browser_Next, () => _ = model.FindAsync(false), "findNext")), ("Auto", Bar(AppIcon.Close, Texts.Browser_CloseFind, model.CloseFind, "findClose"))).With(g => { g.Height = 32; g.Padding = new Thickness(10, 0, 10, 0); });
            find.Loaded += (_, _) => find?.Focus(FocusState.Programmatic);
        }
        missed!.Shown(model.FindMissed);
        foreach (var b in ((Grid)findBar.Child).Children.OfType<SoftButton>().Take(2)) Enable(b, model.FindText.Length > 0);
    }

    // The device toolbar

    private void Fit()
    {
        if (room.ActualWidth <= 0) return;
        var v = model.Fit(room.ActualWidth, room.ActualHeight);
        (stage.Width, stage.Height) = (v.page.width, v.page.height);
        handle.Shown(model.DeviceBar && model.Url is not null);
        var state = $"{model.DeviceBar}{model.Device.preset}{model.Device.lockAspect}{v.canRotate}{(int)v.size.width}x{(int)v.size.height}";
        if (state == shownDevice) return;
        shownDevice = state;
        if (!model.DeviceBar) { deviceBar.Child = null; return; }
        void Change(BrowserDeviceChange change) => model.Change(room.ActualWidth, room.ActualHeight, change);
        TextBox Side(double value, string label, Func<uint, BrowserDeviceChange> change)
        {
            var now = (uint)value;
            var box = Fields.Text(now.ToString(), "", 56, height: 26, label: label).With(b => { b.FontSize = 12.5; b.CornerRadius = new CornerRadius(6); b.BorderBrush = Tokens.Brush("Border"); b.Padding = new Thickness(8, 3, 4, 0); });
            return box.Tip(label).Commit(text => { if (Rust.BrowserDimensionInput(text, now) is { } n) Change(change(n)); else box.Text = now.ToString(); });
        }
        var preset = new SoftButton { Width = 144, MinHeight = 26, Padding = new Thickness(8, 0, 8, 0), HorizontalContentAlignment = HorizontalAlignment.Stretch, Content = Kit.Line(4, ("*", Kit.Text(model.Device.preset, 12.5)), ("Auto", Kit.Icon(AppIcon.Expand, 10, "TextMuted"))) }
            .Colors(null, "Fg06").Named($"{Texts.Browser_Size}, {model.Device.preset}", "fd.browser.preset");
        preset.Does(() => Activity.ShowMenu(preset, [.. Rust.BrowserPresets().Select(p => new ActivityMenuItem(p.name, p.label) { Checked = p.name == model.Device.preset, Run = () => model.ChoosePreset(p.name) })]));
        var locked = model.Device.lockAspect;
        var turn = Bar(AppIcon.Turn, Texts.Browser_Rotate, () => Change(new BrowserDeviceChange.Rotate()), "rotate");
        Enable(turn, v.canRotate);
        deviceBar.BorderBrush = Tokens.Brush("Border", 0.7);
        deviceBar.BorderThickness = new Thickness(0, 0, 0, 1);
        deviceBar.Child = Kit.Line(4, ("Auto", preset), ("Auto", Side(v.size.width, Texts.Browser_Width, w => new BrowserDeviceChange.SetWidth(w)).Id("fd.browser.width")), ("Auto", Kit.Text("×", 12, "TextMuted")),
            ("Auto", Side(v.size.height, Texts.Browser_Height, h => new BrowserDeviceChange.SetHeight(h)).Id("fd.browser.height")),
            ("Auto", Bar(AppIcon.Link, locked ? Texts.Browser_Unlock : Texts.Browser_Lock, () => Change(new BrowserDeviceChange.ToggleLock()), "lock").With(b => { if (locked) { b.Background = Tokens.Brush("Pill"); ((RoleIcon)b.Content).Foreground = Tokens.Brush("Working"); } })),
            ("Auto", turn), ("*", new Border()), ("Auto", Bar(AppIcon.Close, Texts.Browser_CloseDevice, () => model.ShowDeviceBar(false), "deviceClose"))).With(g => { g.Height = 38; g.Padding = new Thickness(6, 0, 6, 0); });
    }

    /// <summary>The bottom left corner, dragged: to the left it widens, down it lengthens. The arrows do the same.</summary>
    private FrameworkElement Handle()
    {
        var grip = new SoftButton { Width = 18, Height = 18, CornerRadius = new CornerRadius(5), Padding = new Thickness(0), Content = Kit.Icon(AppIcon.Maximize, 11, "TextMuted") };
        grip.Background = Glass.Brush();
        ViewSize? from = null;
        Windows.Foundation.Point at = default;
        void Drag(double dx, double dy) => model.Change(room.ActualWidth, room.ActualHeight, new BrowserDeviceChange.Drag(from!, dx, dy));
        grip.AddHandler(PointerPressedEvent, new Microsoft.UI.Xaml.Input.PointerEventHandler((_, e) => { if (!grip.CapturePointer(e.Pointer)) return; from = model.Fit(room.ActualWidth, room.ActualHeight).size; at = e.GetCurrentPoint(room).Position; }), true);
        grip.AddHandler(PointerMovedEvent, new Microsoft.UI.Xaml.Input.PointerEventHandler((_, e) => { if (from is null) return; var p = e.GetCurrentPoint(room).Position; Drag(p.X - at.X, p.Y - at.Y); }), true);
        grip.AddHandler(PointerReleasedEvent, new Microsoft.UI.Xaml.Input.PointerEventHandler((_, e) => { from = null; grip.ReleasePointerCapture(e.Pointer); }), true);
        grip.PointerCaptureLost += (_, _) => from = null;
        grip.KeyDown += (_, e) =>
        {
            var (dx, dy) = e.Key switch { VirtualKey.Left => (-5, 0), VirtualKey.Right => (5, 0), VirtualKey.Down => (0, 10), VirtualKey.Up => (0, -10), _ => (0, 0) };
            if (dx == 0 && dy == 0) return;
            from = model.Fit(room.ActualWidth, room.ActualHeight).size;
            Drag(dx, dy);
            from = null;
            e.Handled = true;
        };
        return new ResizeCorner(grip.Tip(Texts.Browser_Resize).Named(Texts.Browser_Resize, "fd.browser.resize"));
    }

    /// <summary>Around the button: a class made from it cannot take its style.</summary>
    private sealed partial class ResizeCorner : Grid
    {
        public ResizeCorner(SoftButton grip)
        {
            (HorizontalAlignment, VerticalAlignment, Margin) = (HorizontalAlignment.Left, VerticalAlignment.Bottom, new Thickness(4));
            ProtectedCursor = InputSystemCursor.Create(InputSystemCursorShape.SizeNortheastSouthwest);
            Children.Add(grip);
        }
    }

    // The drawing

    private void Ink()
    {
        ink.Children.Clear();
        var red = Tokens.Fixed(0xFF3B30);
        foreach (var stroke in model.Drawing.strokes)
        {
            if (stroke.Count == 1) ink.Children.Add(new Ellipse { Width = 4, Height = 4, Fill = red, Margin = new Thickness(stroke[0].x - 2, stroke[0].y - 2, 0, 0) });
            else if (stroke.Count > 1)
            {
                var line = new Polyline { Stroke = red, StrokeThickness = 3, StrokeLineJoin = PenLineJoin.Round, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round };
                foreach (var p in stroke) line.Points.Add(new(p.x, p.y));
                ink.Children.Add(line);
            }
        }
        (ink.Width, ink.Height) = (stage.ActualWidth, stage.ActualHeight);
        Enable(undo, model.Drawing.canUndo);
        Enable(clear, model.Drawing.canClear);
    }

    // The page that did not load

    private void Failure()
    {
        var now = model.Failure is { } f ? f.Host + f.Why + details : "";
        if (now == shownFailure) return;
        shownFailure = now;
        if (model.Failure is not { } x) { details = false; failure.Child = null; failure.Shown(false); return; }
        static TextBlock Line(string text) => Kit.Text(text, 13, "TextMuted", wrap: true);
        failure.Background = Tokens.Brush("Canvas");
        failure.Child = new ScrollViewer
        {
            Padding = new Thickness(32), VerticalContentAlignment = VerticalAlignment.Center,
            Content = Kit.Column(12, Kit.Icon(AppIcon.Warning, 22, "TextMuted").With(i => i.HorizontalAlignment = HorizontalAlignment.Left), Kit.Text(Texts.Browser_Unreachable, 18, "TextStrong", FontWeights.SemiBold, wrap: true).Heading(1), Line(Texts.Browser_NoAnswer.Fill(("host", x.Host))),
                Kit.Column(3, Line(Texts.Browser_Try), Line(Texts.Browser_TryConnection), Line(Texts.Browser_TryProxy)),
                details ? Kit.Text(x.Why, 12, "TextMuted", wrap: true, mono: true).With(t => t.IsTextSelectionEnabled = true).Id("fd.browser.why") : null,
                Kit.Row(8, SoftButton.Action(Texts.Browser_Reload, () => model.Reload(), prominent: true).Id("fd.browser.failure.reload"), SoftButton.Action(Texts.Browser_OpenBrowser, model.OpenOutside), SoftButton.Action(Texts.Browser_Details, () => { details = !details; Failure(); }).Id("fd.browser.failure.details"))),
        };
        failure.Shown(true).Id("fd.browser.failure");
    }

    // Without a page

    private void Empty()
    {
        empty.Shown(model.Url is null);
        if (model.Url is not null) { shownEmpty = "?"; return; }
        var now = string.Join('|', model.Recents.Select(r => r.url + r.title)) + "#" + string.Join('|', model.Servers.Select(s => s.label));
        if (now == shownEmpty) return;
        shownEmpty = now;
        if (model.Recents.Count + model.Servers.Count == 0)
        {
            empty.Child = Kit.Column(8, Kit.Icon(AppIcon.Globe, 20, "TextMuted"), Kit.Text(Texts.Browser_None, 14, "TextStrong", FontWeights.Medium).Heading(1),
                Kit.Text(Texts.Browser_NoneDetail, 13, "TextMuted", wrap: true).With(t => { t.MaxWidth = 320; t.TextAlignment = TextAlignment.Center; })).With(c => { c.VerticalAlignment = VerticalAlignment.Center; foreach (var e in c.Children.Cast<FrameworkElement>()) e.HorizontalAlignment = HorizontalAlignment.Center; }).Id("fd.browser.empty");
            return;
        }
        var column = new StackPanel { Spacing = 2, MaxWidth = 520, Padding = new Thickness(12, 16, 12, 16) };
        if (model.Recents.Count > 0)
        {
            column.Children.Add(Kit.Line(8, ("*", Kit.Text(Texts.Browser_Recent, 12, "TextMuted", FontWeights.Medium).Heading(2)), ("Auto", SoftButton.Ghost(Texts.Browser_Clear, () => model.Forget(null), text: "TextMuted").Tip(Texts.Browser_ClearHistory).Id("fd.browser.clearRecents"))).Pad(8, 0, 2, 4));
            foreach (var r in model.Recents) column.Children.Add(Recent(r));
        }
        if (model.Servers.Count > 0)
        {
            column.Children.Add(Kit.Row(8, Kit.Icon(AppIcon.Server, 13, "TextMuted"), Kit.Text(Texts.Browser_Servers, 12, "TextMuted", FontWeights.Medium).Heading(2)).Pad(8, model.Recents.Count > 0 ? 20 : 0, 8, 4));
            foreach (var s in model.Servers)
            {
                column.Children.Add(SoftButton.OfRow(Kit.Line(8, ("16", new Ellipse { Width = 6, Height = 6, Fill = Tokens.Brush("Added") }), ("Auto", Kit.Text(s.name, 13)), ("*", Kit.Text($"localhost:{s.port}", 11.5, "TextMuted")), ("Auto", Kit.Text(Texts.Browser_Listening, 11, "TextDim"))), () => model.Navigate(s.url), 28)
                    .With(b => b.Padding = new Thickness(8, 5, 8, 5)).Named(s.label, "fd.browser.server." + s.port));
            }
            column.Children.Add(Kit.Text(Texts.Browser_ServersNote, 11.5, "TextMuted", wrap: true).Pad(8, 4, 8, 0));
        }
        empty.Child = new ScrollViewer { Content = column, HorizontalScrollMode = ScrollMode.Disabled };
    }

    private Grid Recent(BrowserRecent r)
    {
        var open = SoftButton.OfRow(Kit.Line(8, ("16", Kit.Icon(r.isLocal ? AppIcon.Server : AppIcon.Globe, 13, "TextMuted")), ("*", Kit.Column(1, Kit.Text(r.title, 13), Kit.Text(r.url, 11.5, "TextMuted")))), () => model.Navigate(r.url)).With(b => b.Padding = new Thickness(8, 5, 8, 5)).Tip(r.url).Named($"{r.title}, {r.url}", "fd.browser.recent");
        var row = Kit.Line(0, ("*", open), ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Browser_RemoveRecent, () => model.Forget(r.url), 20, 11, "TextDim").Id("fd.browser.recent.remove")));
        open.ContextFlyout = Activity.Menu([new("open", Texts.Browser_Open) { Run = () => model.Navigate(r.url) }, new("copy", Texts.Browser_CopyLink) { Run = () => services.Copy(r.url, "") }, new("remove", Texts.Browser_RemoveRecent) { Run = () => model.Forget(r.url), SeparatorBefore = true }]);
        return row;
    }

    // The toast, the cards

    private void Card()
    {
        var now = model.Capture is { } c ? $"c{c}{model.CapturePathCopied}" : model.Film is { } f ? $"f{f}" : model.Toast is { } t ? "t" + t : "";
        if (now == shownCard) return;
        shownCard = now;
        card.Child = model.Capture is { } shot ? Saved(Texts.Browser_Saved, shot, model.CapturePathCopied, model.CopyCapturePath, model.DismissCapture)
            : model.Film is { } film ? Saved(Texts.Browser_FilmSaved, film, false, model.CopyFilmPath, model.DismissFilm)
            : model.Toast is { } words ? Kit.Box(Kit.Text(words, 12.5, "TextStrong", FontWeights.Medium).Id("fd.browser.toast").With(x => AutomationProperties.SetLiveSetting(x, AutomationLiveSetting.Polite)), "ComposerBg", "Border", 15, new Thickness(12, 7, 12, 7)) : null;
        if (card.Child is { } child) Motion.FadeIn(child);
    }

    private Border Saved(string title, string file, bool copied, Action copy, Action dismiss) => Kit.Box(Kit.Column(8,
        Kit.Line(6, ("Auto", Kit.Icon(AppIcon.CheckCircle, 14, "Added").With(i => i.IconVariant = FluentIcons.Common.IconVariant.Filled)), ("*", Kit.Text(title, 12.5, "TextStrong", FontWeights.SemiBold)), ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Browser_Dismiss, dismiss, 20, 11, "TextMuted").Id("fd.browser.card.dismiss"))),
        Kit.Text(Path.GetFileName(file), 11.5, "TextMuted").Tip(file),
        Kit.Row(6, SoftButton.Action(Texts.Browser_Attach, () => model.Attach(file), prominent: true, height: 24).Id("fd.browser.card.attach"), SoftButton.Action(copied ? Texts.Browser_Copied : Texts.Browser_CopyPath, copy, height: 24).With(b => b.IsEnabled = !copied).Id("fd.browser.card.copy"),
            SoftButton.Action(Texts.Browser_Reveal, () => WindowsFiles.Reveal(file), height: 24))), "ComposerBg", "Border", 10, new Thickness(12)).With(b => { b.Width = 356; Motion.Shadow(b, 16); }).Named(title, "fd.browser.card");
}

/// <summary>The captures of the browser on the clipboard and in Downloads.</summary>
internal sealed class CaptureStore(Action<string> log) : ICaptureStore
{
    public string? Folder
    {
        get
        {
            if (Environment.GetEnvironmentVariable("FONDATION_CAPTURE_DIR") is { Length: > 0 } given) return given;
            try { return Windows.Storage.UserDataPaths.GetDefault().Downloads is { Length: > 0 } d && Directory.Exists(d) ? d : Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory); }
            catch (System.Runtime.InteropServices.COMException) { return Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory); }
        }
    }

    public bool CopyPicture(byte[] png)
    {
        try
        {
            var stream = new Windows.Storage.Streams.InMemoryRandomAccessStream();
            using (var writer = new Windows.Storage.Streams.DataWriter(stream.GetOutputStreamAt(0))) { writer.WriteBytes(png); writer.StoreAsync().AsTask().Wait(); writer.DetachStream(); }
            var data = new Windows.ApplicationModel.DataTransfer.DataPackage();
            data.SetBitmap(Windows.Storage.Streams.RandomAccessStreamReference.CreateFromStream(stream));
            Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(data);
            Windows.ApplicationModel.DataTransfer.Clipboard.Flush();
            return true;
        }
        catch (Exception e) when (e is System.Runtime.InteropServices.COMException or UnauthorizedAccessException or AggregateException) { log($"clipboard: {e.HResult:X8}"); return false; }
    }
}
