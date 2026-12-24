using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;

namespace Fondation.App.Platform;

/// <summary>
/// What a capture shows and plays: a veil of light on the window, its picture that flies to the draft, a sound
/// (SnapShotEffects). The layers let the pointer through and never take the keyboard. UI thread.
/// </summary>
internal static class CaptureEffects
{
    // Layered, through for the pointer, on top, without a button in the taskbar, never active.
    private const uint Through = 0x80000 | 0x20 | 0x8 | 0x80 | 0x8000000, Popup = 0x80000000, White = 0x6, Picture = 0xE;

    /// <summary>White at 22 percent with an edge of 2 at 60, gone in 0.35 s.</summary>
    public static void Flash(CapturedWindow w)
    {
        nint fill = Layer(White, w.Left, w.Top, w.Width, w.Height), edge = Layer(White, w.Left, w.Top, w.Width, w.Height);
        SetWindowRgn(fill, CreateRoundRectRgn(0, 0, w.Width, w.Height, 20, 20), false);
        var ring = CreateRoundRectRgn(0, 0, w.Width, w.Height, 20, 20);
        var hole = CreateRoundRectRgn(2, 2, w.Width - 2, w.Height - 2, 18, 18);
        _ = CombineRgn(ring, ring, hole, 4);
        DeleteObject(hole);
        SetWindowRgn(edge, ring, false);
        Animate(350, t =>
        {
            SetLayeredWindowAttributes(fill, 0, (byte)(255 * 0.22 * (1 - t)), 2);
            SetLayeredWindowAttributes(edge, 0, (byte)(255 * 0.6 * (1 - t)), 2);
        }, fill, edge);
    }

    /// <summary>The picture, 96 wide, from the window to the foot of ours in 0.45 s.</summary>
    public static void Fly(CapturedWindow w, nint to)
    {
        if (!GetWindowRect(to, out var end)) return;
        var scale = GetDpiForWindow(to) / 96.0;
        int width = (int)(96 * scale), height = Math.Max(1, (int)(width * (double)w.Height / w.Width));
        var bitmap = Small(w, width, height);
        double fromX = w.Left + (w.Width - width) / 2.0, fromY = w.Top + (w.Height - height) / 2.0;
        double toX = (end.Left + end.Right - width) / 2.0, toY = end.Bottom - 90 * scale - height;
        var layer = Layer(Picture, (int)fromX, (int)fromY, width, height);
        SetWindowRgn(layer, CreateRoundRectRgn(0, 0, width, height, (int)(20 * scale), (int)(20 * scale)), false);
        SendMessage(layer, 0x172, 0, bitmap);
        Animate(450, t =>
        {
            // Slow at both ends.
            var e = t < 0.5 ? 2 * t * t : 1 - Math.Pow(-2 * t + 2, 2) / 2;
            SetWindowPos(layer, 0, (int)(fromX + (toX - fromX) * e), (int)(fromY + (toY - fromY) * e), 0, 0, 0x1 | 0x4 | 0x10);
            SetLayeredWindowAttributes(layer, 0, (byte)(255 * (1 - 0.85 * e)), 2);
        }, () => DeleteObject(bitmap), layer);
    }

    /// <summary><c>soft-pop</c> is the breath of air, <c>camera-shutter</c> the click. Both are made here, no file is shipped.</summary>
    public static void Play(string sound)
    {
        if (sound == "off") return;
        // From the memory, without waiting: the bytes stay where they are for as long as the app runs.
        PlaySound((sound == "camera-shutter" ? Click : Whoosh).Value.AddrOfPinnedObject(), 0, 0x4 | 0x1 | 0x2);
    }

    private static readonly Random noise = new(7);
    private static double smooth;

    private static readonly Lazy<GCHandle> Whoosh = new(() => Wave(0.32, t =>
    {
        // Noise that gets clearer, then fades.
        smooth += (noise.NextDouble() * 2 - 1 - smooth) * (0.04 + 0.30 * Math.Sin(Math.PI * Math.Min(1, t / 0.26)));
        return smooth * 0.5 * Math.Pow(Math.Sin(Math.PI * t / 0.32), 1.5);
    }));

    private static readonly Lazy<GCHandle> Click = new(() => Wave(0.09, t =>
    {
        double Tick(double at) => t < at ? 0 : (noise.NextDouble() * 2 - 1) * Math.Exp(-(t - at) * 420);
        return 0.35 * (Tick(0) + 0.8 * Tick(0.045));
    }));

    /// <summary>One channel, 44100 a second, 16 bits.</summary>
    private static GCHandle Wave(double seconds, Func<double, double> at)
    {
        const int Rate = 44100;
        var count = (int)(seconds * Rate);
        using var stream = new MemoryStream();
        using var w = new BinaryWriter(stream);
        w.Write("RIFF"u8); w.Write(36 + count * 2); w.Write("WAVEfmt "u8); w.Write(16); w.Write((short)1); w.Write((short)1);
        w.Write(Rate); w.Write(Rate * 2); w.Write((short)2); w.Write((short)16); w.Write("data"u8); w.Write(count * 2);
        for (var i = 0; i < count; i++) w.Write((short)(Math.Clamp(at(i / (double)Rate), -1, 1) * short.MaxValue));
        return GCHandle.Alloc(stream.ToArray(), GCHandleType.Pinned);
    }

    private static void Animate(double ms, Action<double> step, params nint[] layers) => Animate(ms, step, () => { }, layers);

    private static void Animate(double ms, Action<double> step, Action done, params nint[] layers)
    {
        step(0);
        foreach (var l in layers) SetWindowPos(l, -1, 0, 0, 0, 0, 0x1 | 0x2 | 0x10 | 0x40);
        var clock = System.Diagnostics.Stopwatch.StartNew();
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(15) };
        timer.Tick += (_, _) =>
        {
            var t = clock.Elapsed.TotalMilliseconds / ms;
            if (t < 1) { step(t); return; }
            timer.Stop();
            foreach (var l in layers) DestroyWindow(l);
            done();
        };
        timer.Start();
    }

    private static nint Layer(uint kind, int x, int y, int width, int height) => CreateWindowEx(Through, "STATIC", "", Popup | kind, x, y, width, height, 0, 0, 0, 0);

    private static nint Small(CapturedWindow w, int width, int height)
    {
        var screen = GetDC(0);
        var dc = CreateCompatibleDC(screen);
        var bitmap = CreateCompatibleBitmap(screen, width, height);
        var before = SelectObject(dc, bitmap);
        var head = new int[] { 40, w.Width, -w.Height, 1 | 32 << 16, 0, 0, 0, 0, 0, 0 };
        _ = SetStretchBltMode(dc, 4);
        _ = StretchDIBits(dc, 0, 0, width, height, 0, 0, w.Width, w.Height, w.Pixels, head, 0, 0xCC0020);
        SelectObject(dc, before);
        DeleteDC(dc);
        _ = ReleaseDC(0, screen);
        return bitmap;
    }

    [StructLayout(LayoutKind.Sequential)] private struct Rect { public int Left, Top, Right, Bottom; }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "CreateWindowExW")]
    private static extern nint CreateWindowEx(uint extra, string kind, string title, uint style, int x, int y, int width, int height, nint parent, nint menu, nint module, nint data);
    [DllImport("user32.dll")] private static extern bool DestroyWindow(nint window);
    [DllImport("user32.dll")] private static extern bool SetLayeredWindowAttributes(nint window, uint key, byte alpha, uint flags);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(nint window, nint after, int x, int y, int width, int height, uint flags);
    [DllImport("user32.dll")] private static extern int SetWindowRgn(nint window, nint region, bool redraw);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(nint window, out Rect rect);
    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(nint window);
    [DllImport("user32.dll", EntryPoint = "SendMessageW")] private static extern nint SendMessage(nint window, uint message, nint w, nint l);
    [DllImport("user32.dll")] private static extern nint GetDC(nint window);
    [DllImport("user32.dll")] private static extern int ReleaseDC(nint window, nint dc);
    [DllImport("gdi32.dll")] private static extern nint CreateRoundRectRgn(int left, int top, int right, int bottom, int width, int height);
    [DllImport("gdi32.dll")] private static extern int CombineRgn(nint to, nint a, nint b, int mode);
    [DllImport("gdi32.dll")] private static extern bool DeleteObject(nint thing);
    [DllImport("gdi32.dll")] private static extern nint CreateCompatibleDC(nint dc);
    [DllImport("gdi32.dll")] private static extern nint CreateCompatibleBitmap(nint dc, int width, int height);
    [DllImport("gdi32.dll")] private static extern nint SelectObject(nint dc, nint thing);
    [DllImport("gdi32.dll")] private static extern bool DeleteDC(nint dc);
    [DllImport("gdi32.dll")] private static extern int SetStretchBltMode(nint dc, int mode);
    [DllImport("gdi32.dll")] private static extern int StretchDIBits(nint dc, int x, int y, int width, int height, int fromX, int fromY, int fromWidth, int fromHeight, byte[] bits, int[] info, uint usage, uint operation);
    [DllImport("winmm.dll", EntryPoint = "PlaySoundW")] private static extern bool PlaySound(nint sound, nint module, uint flags);
}
