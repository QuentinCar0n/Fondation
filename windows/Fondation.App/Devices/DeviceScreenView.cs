using System.Runtime.InteropServices;
using Fondation.App.Controls;
using Fondation.App.Devices;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;
using Windows.Storage.Streams;
using Windows.System;

namespace Fondation.App.DeviceViews;

/// <summary>
/// The pictures of a device, one after the other (DeviceLiveThumb). The video of the core is for the simulators of a Mac;
/// this app has no decoder for it and takes the pictures the machine gives beside it.
/// </summary>
internal sealed partial class DevicePicture : UserControl
{
    private readonly Image image = new() { Stretch = Stretch.Uniform };
    private readonly DeviceScreen? screen;
    private byte[]? next;
    private bool decoding;

    /// <summary>Pixels of the last picture; null before the first one.</summary>
    public Windows.Foundation.Size? Size { get; private set; }

    /// <summary>Its size is another, or the words before the first picture are.</summary>
    public event Action? Changed;
    public string Waiting { get; private set; } = "";

    public DevicePicture(DevicesModel devices, DeviceInfo device, DeviceProfile profile)
    {
        IsTabStop = false;
        Content = image;
        if (devices.Client is not { } client) return;
        screen = new DeviceScreen(client, new DeviceScreenOptions(device.id, "android", profile, false), new Observer(this));
        Waiting = screen.View().waitingText;
        // What is hidden stops: the machine stops a device that nobody watches.
        this.While(screen.Start, screen.Stop);
    }

    private sealed class Observer(DevicePicture owner) : DeviceScreenObserver
    {
        private readonly WeakReference<DevicePicture> owner = new(owner);

        public void OnView(DeviceScreenView view)
        {
            if (owner.TryGetTarget(out var o)) o.DispatcherQueue.TryEnqueue(() => { o.Waiting = view.waitingText; o.Changed?.Invoke(); });
        }

        public void OnPicture(byte[] data)
        {
            if (!owner.TryGetTarget(out var o)) return;
            Interlocked.Exchange(ref o.next, data);
            o.DispatcherQueue.TryEnqueue(() => _ = o.DrawAsync());
        }

        public void OnFormat(DesktopFormat format) { }
        public void OnFrame(DesktopFrame frame) { }
    }

    private async Task DrawAsync()
    {
        if (decoding) return;
        decoding = true;
        try
        {
            while (Interlocked.Exchange(ref next, null) is { } data)
            {
                using var bytes = new InMemoryRandomAccessStream();
                using (var writer = new DataWriter(bytes.GetOutputStreamAt(0))) { writer.WriteBytes(data); await writer.StoreAsync(); writer.DetachStream(); }
                var map = new BitmapImage();
                await map.SetSourceAsync(bytes);
                image.Source = map;
                var now = new Windows.Foundation.Size(map.PixelWidth, map.PixelHeight);
                if (Size == now) continue;
                Size = now;
                Changed?.Invoke();
            }
        }
        // A picture that is cut: the next one replaces it.
        catch (COMException) { }
        finally { decoding = false; }
    }
}

/// <summary>The screen of the open device under the mouse (DeviceTouchScreen): what a gesture sends is the core's.</summary>
internal sealed partial class DeviceTouchView : GroupView
{
    private readonly OpenDevice open;
    private readonly DevicePicture picture;
    private readonly DeviceTouchSurface surface = new();
    private readonly Border frame;
    private readonly Canvas marks = new() { IsHitTestVisible = false };
    private readonly RotateTransform turn = new();
    private readonly Line trail = new() { StrokeThickness = 3, Stroke = Tokens.Fixed(0xFFFFFF, 0.22), StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round };
    private bool down;

    public DeviceTouchView(OpenDevice open, DevicePicture picture)
    {
        (this.open, this.picture) = (open, picture);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        picture.RenderTransform = turn;
        picture.RenderTransformOrigin = new(0.5, 0.5);
        frame = new Border { CornerRadius = new CornerRadius(22), HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top, Background = Tokens.Fixed(0x141414), Child = new Grid { Children = { picture } } };
        Motion.Shadow(frame, 24);
        Content = new Grid { Background = Tokens.Clear, Children = { frame, marks } };
        SizeChanged += (_, _) => Place();
        picture.Changed += Place;
        void Take(DeviceTouchUpdate u, Windows.Foundation.Point p)
        {
            marks.Children.Clear();
            if (u.trailFrom is { } from) { (trail.X1, trail.Y1, trail.X2, trail.Y2) = (from.x, from.y, p.X, p.Y); marks.Children.Add(trail); }
            if (u.ring is { } at) Ring(at.x, at.y);
            if (u.input is { } input) _ = open.SendAsync(input);
        }
        PointerPressed += (_, e) =>
        {
            if (!e.GetCurrentPoint(this).Properties.IsLeftButtonPressed) return;
            var p = e.GetCurrentPoint(this).Position;
            if (p.X < frame.Margin.Left || p.X > frame.Margin.Left + frame.Width || p.Y < frame.Margin.Top || p.Y > frame.Margin.Top + frame.Height) return;
            down = CapturePointer(e.Pointer);
            Take(surface.Down(new(p.X, p.Y), Environment.TickCount64), p);
            e.Handled = true;
        };
        PointerMoved += (_, e) => { if (!down) return; var p = e.GetCurrentPoint(this).Position; Take(surface.Moved(new(p.X, p.Y)), p); };
        PointerReleased += (_, e) =>
        {
            if (!down) return;
            down = false;
            ReleasePointerCapture(e.Pointer);
            var p = e.GetCurrentPoint(this).Position;
            Take(surface.Up(new(p.X, p.Y), Environment.TickCount64), p);
        };
        PointerCaptureLost += (_, _) => { down = false; marks.Children.Clear(); };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetHelpText(this, Texts.Device_Screen);
        this.Id("fd.device.screen");
        this.While(() => open.Changed += Place, () => open.Changed -= Place);
    }

    private void Place()
    {
        if (ActualWidth < 1 || ActualHeight < 1) return;
        ViewSize? size = picture.Size is { } s ? new(s.Width, s.Height) : null;
        var place = surface.Layout(new DevicePictureLayout(new(ActualWidth, ActualHeight), size, open.Orientation, false));
        var r = place.rect;
        (frame.Width, frame.Height, frame.Margin) = (r.width, r.height, new Thickness(r.x, r.y, 0, 0));
        // A turned picture is laid out as it is, then turned around its middle.
        var turned = place.turn != DeviceTurn.None;
        (picture.Width, picture.Height) = turned ? (r.height, r.width) : (r.width, r.height);
        turn.Angle = place.turn switch { DeviceTurn.Left => -90, DeviceTurn.Right => 90, _ => 0 };
        picture.Margin = turned ? new Thickness((r.width - r.height) / 2, (r.height - r.width) / 2, (r.width - r.height) / 2, (r.height - r.width) / 2) : default;
        var d = open.Device;
        var text = Rust.DeviceScreenText(d.name, d.runtime, open.Orientation, size, false);
        this.Named(text.label);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetItemStatus(this, text.value);
    }

    private async void Ring(double x, double y)
    {
        var ring = new Ellipse { Width = 18, Height = 18, Stroke = Tokens.Fixed(0xFFFFFF, 0.5), StrokeThickness = 1.5 };
        Canvas.SetLeft(ring, x - 9);
        Canvas.SetTop(ring, y - 9);
        marks.Children.Add(ring);
        await Task.Delay(120);
        marks.Children.Remove(ring);
    }
}

/// <summary>"Type on device" (DeviceTypeBar).</summary>
internal sealed partial class DeviceTypeBar : UserControl
{
    public DeviceTypeBar(OpenDevice open)
    {
        IsTabStop = false;
        MaxWidth = 320;
        var field = Fields.Text("", Texts.Device_Type, double.NaN).With(b => { b.FontSize = 13; b.Background = Tokens.Clear; }).Id("fd.device.type");
        void Go(bool enter)
        {
            var text = field.Text;
            field.Text = "";
            if (enter || text.Length > 0) _ = open.TypeAsync(text, enter);
        }
        var send = SoftButton.OfIcon(AppIcon.Send, Texts.Device_TypeSend, () => Go(false), 24, 13, "Fg").Shown(false).Id("fd.device.type.send");
        field.TextChanged += (_, _) => send.Shown(field.Text.Length > 0);
        field.KeyDown += (_, e) => { if (e.Key == VirtualKey.Enter) { e.Handled = true; Go(true); } };
        Content = new Border
        {
            CornerRadius = new CornerRadius(20), Padding = new Thickness(12, 4, 8, 4), Background = Glass.Brush(), BorderBrush = Tokens.Brush("GlassBorder"), BorderThickness = new Thickness(1),
            Child = Kit.Line(4, ("Auto", Kit.Icon(AppIcon.Keyboard, 13, "TextMuted")), ("*", field), ("Auto", send), ("Auto", SoftButton.OfIcon(AppIcon.ArrowEnter, Texts.Device_Return, () => Go(true), 24, 13, "TextMuted").Id("fd.device.return"))),
        };
    }
}

/// <summary>The device over the chat, 220 by 320 at its bottom right (FloatingDeviceView).</summary>
internal sealed partial class FloatingDevice : UserControl
{
    private readonly DevicesModel devices;
    private string? shown;

    public FloatingDevice(AppServices services, DevicesModel devices)
    {
        this.devices = devices;
        IsTabStop = false;
        (HorizontalAlignment, VerticalAlignment, Margin) = (HorizontalAlignment.Right, VerticalAlignment.Bottom, new Thickness(0, 0, 20, 20));
        void Draw()
        {
            var id = devices.Floating;
            if (id == shown) return;
            shown = id;
            Content = id is null || devices.View?.devices.Find(d => d.id == id) is not { } device ? null : Make(services, device);
        }
        this.While(() => { devices.Changed += Draw; Draw(); }, () => devices.Changed -= Draw);
    }

    private Grid Make(AppServices services, DeviceInfo device)
    {
        void Back()
        {
            devices.Panel?.ReturnDevice();
            services.Shell.Panel = services.Shell.Panel.OpenTab(Surfaces.SurfaceOffer.DeviceId);
        }
        void Close() => devices.Panel?.FloatDevice(null);
        var picture = new Border { CornerRadius = new CornerRadius(12), Background = Tokens.Fixed(0x141414), Child = new DevicePicture(devices, device, DeviceProfile.Tile) };
        Motion.Shadow(picture, 24);
        var close = SoftButton.OfIcon(AppIcon.Close, Texts.Device_CloseFloat, Close, 20, 11, "Fg").With(b => { b.Background = Glass.Brush(); b.CornerRadius = new CornerRadius(10); b.HorizontalAlignment = HorizontalAlignment.Right; b.VerticalAlignment = VerticalAlignment.Top; b.Margin = new Thickness(5); }).Id("fd.device.floating.close");
        var all = new Grid { Width = 220, Height = 320, Children = { picture, close } };
        picture.DoubleTapped += (_, _) => Back();
        all.ContextFlyout = Activity.Menu([new("return", Texts.Device_ReturnFloat) { Run = Back }, new("close", Texts.Device_CloseFloat) { Run = Close }]);
        return all;
    }
}
