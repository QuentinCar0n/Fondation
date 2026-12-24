using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using Windows.Graphics.Imaging;

namespace Fondation.App.Platform;

/// <summary>A window as a picture: its pixels, where it is, and the name of its program.</summary>
internal sealed record CapturedWindow(byte[] Pixels, int Width, int Height, int Left, int Top, string App)
{
    public async Task SaveAsync(string file)
    {
        using var stream = new MemoryStream();
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream.AsRandomAccessStream());
        encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Ignore, (uint)Width, (uint)Height, 96, 96, Pixels);
        await encoder.FlushAsync();
        await File.WriteAllBytesAsync(file, stream.ToArray());
    }
}

/// <summary>The picture of a window, drawn by the window itself: what covers it is not in it, and no permission is asked.</summary>
internal static class WindowCapture
{
    /// <summary>The window in front, or 0 when it is one of ours or none.</summary>
    public static nint Foreground()
    {
        var window = GetForegroundWindow();
        if (window == 0) return 0;
        _ = GetWindowThreadProcessId(window, out var process);
        return process == Environment.ProcessId ? 0 : window;
    }

    /// <summary>
    /// Runs what brings our window in front. Windows refuses it to a program that did not get the last key itself, and a
    /// hook of the keyboard only looks on: for that moment this thread shares the input of the window in front.
    /// </summary>
    public static void WithInputOfForeground(Action show)
    {
        var mine = GetCurrentThreadId();
        var theirs = GetWindowThreadProcessId(GetForegroundWindow(), out _);
        var joined = theirs != 0 && theirs != mine && AttachThreadInput(mine, theirs, true);
        try { show(); }
        finally { if (joined) AttachThreadInput(mine, theirs, false); }
    }

    /// <summary>Null: the window is gone, too small, or gives no picture.</summary>
    public static CapturedWindow? Take(nint window)
    {
        if (!IsWindowVisible(window) || IsIconic(window) || !GetWindowRect(window, out var outer)) return null;
        // Without the edge that Windows adds and does not show.
        if (DwmGetWindowAttribute(window, 9, out var seen, Marshal.SizeOf<Rect>()) != 0) seen = outer;
        int width = outer.Right - outer.Left, height = outer.Bottom - outer.Top, w = seen.Right - seen.Left, h = seen.Bottom - seen.Top;
        if (w <= 40 || h <= 0 || width > 32000 || height > 32000) return null;

        var screen = GetDC(0);
        var dc = CreateCompatibleDC(screen);
        var bitmap = CreateCompatibleBitmap(screen, width, height);
        var before = SelectObject(dc, bitmap);
        try
        {
            // 2: with what the graphics card draws (browsers, WinUI).
            if (!PrintWindow(window, dc, 2)) return null;
            var all = new byte[width * height * 4];
            var head = new BitmapInfo { Size = 40, Width = width, Height = -height, Planes = 1, Bits = 32 };
            SelectObject(dc, before);
            if (GetDIBits(dc, bitmap, 0, (uint)height, all, ref head, 0) == 0) return null;
            int left = Math.Max(0, seen.Left - outer.Left), top = Math.Max(0, seen.Top - outer.Top);
            (w, h) = (Math.Min(w, width - left), Math.Min(h, height - top));
            var cut = new byte[w * h * 4];
            for (var y = 0; y < h; y++) Buffer.BlockCopy(all, ((y + top) * width + left) * 4, cut, y * w * 4, w * 4);
            return new(cut, w, h, seen.Left, seen.Top, Name(window));
        }
        finally
        {
            SelectObject(dc, before);
            DeleteObject(bitmap);
            DeleteDC(dc);
            _ = ReleaseDC(0, screen);
        }
    }

    /// <summary>The name of the program as its file says it, fit for the name of a file.</summary>
    private static string Name(nint window)
    {
        _ = GetWindowThreadProcessId(window, out var id);
        var name = "";
        try
        {
            using var process = Process.GetProcessById((int)id);
            // A program that runs as administrator does not say its file.
            try { name = process.MainModule?.FileVersionInfo.FileDescription ?? ""; }
            catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException) { }
            if (name.Trim().Length == 0) name = process.ProcessName;
        }
        catch (ArgumentException) { }
        // Some programs give the name of their file as their name.
        if (name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) name = name[..^4];
        name = string.Concat(name.Select(c => Path.GetInvalidFileNameChars().Contains(c) ? ' ' : c)).Trim();
        return name.Length == 0 ? Texts.Snap_Window : name[..Math.Min(60, name.Length)];
    }

    [StructLayout(LayoutKind.Sequential)] private struct Rect { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapInfo { public int Size, Width, Height; public short Planes, Bits; public int Compression, ImageSize, X, Y, Used, Important; public int Color; }

    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] private static extern bool AttachThreadInput(uint thread, uint to, bool on);
    [DllImport("user32.dll")] private static extern nint GetForegroundWindow();
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(nint window, out uint process);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(nint window);
    [DllImport("user32.dll")] private static extern bool IsIconic(nint window);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(nint window, out Rect rect);
    [DllImport("dwmapi.dll")] private static extern int DwmGetWindowAttribute(nint window, int attribute, out Rect rect, int size);
    [DllImport("user32.dll")] private static extern bool PrintWindow(nint window, nint dc, uint flags);
    [DllImport("user32.dll")] private static extern nint GetDC(nint window);
    [DllImport("user32.dll")] private static extern int ReleaseDC(nint window, nint dc);
    [DllImport("gdi32.dll")] private static extern nint CreateCompatibleDC(nint dc);
    [DllImport("gdi32.dll")] private static extern nint CreateCompatibleBitmap(nint dc, int width, int height);
    [DllImport("gdi32.dll")] private static extern nint SelectObject(nint dc, nint thing);
    [DllImport("gdi32.dll")] private static extern bool DeleteObject(nint thing);
    [DllImport("gdi32.dll")] private static extern bool DeleteDC(nint dc);
    [DllImport("gdi32.dll")] private static extern int GetDIBits(nint dc, nint bitmap, uint first, uint lines, byte[] bits, ref BitmapInfo info, uint usage);
}

/// <summary>What is written in a window, by UI Automation: the texts and the names of its controls, line by line.</summary>
internal static class WindowText
{
    private const int MostDeep = 40, MostSeen = 3000, MostLines = 1500, Name = 30005, Value = 30045, Kind = 30003, KindName = 30004;
    // Window, group, pane, tab list: boxes that say nothing of their own.
    private static readonly HashSet<int> Boxes = [50032, 50026, 50033, 50018];
    private const int Text = 50020, Edit = 50004, Document = 50030;

    public static string Read(nint window)
    {
        var lines = new List<string>();
        try
        {
            var automation = (IUIAutomation)Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("ff48dba4-60ef-4201-aa87-54103eef594e"))!)!;
            if (automation.ElementFromHandle(window, out var root) != 0 || automation.ControlViewWalker(out var walker) != 0) return "";
            var seen = 0;
            Walk(root, 0);

            void Walk(IUIAutomationElement at, int deep)
            {
                if (++seen > MostSeen || lines.Count >= MostLines) return;
                var kind = at.GetCurrentPropertyValue(Kind, out var k) == 0 && k is int i ? i : 0;
                string Of(int property) => at.GetCurrentPropertyValue(property, out var v) == 0 && v is string s ? s.Trim() : "";
                if (!Boxes.Contains(kind))
                {
                    var said = Of(Value) is { Length: > 0 } value ? value : Of(Name);
                    if (said.Length > 0) lines.Add(kind is Text or Edit or Document ? said : $"[{Of(KindName)}] {said}");
                }
                if (deep + 1 >= MostDeep || walker.GetFirstChildElement(at, out var child) != 0) return;
                while (child is not null && seen < MostSeen && lines.Count < MostLines)
                {
                    Walk(child, deep + 1);
                    if (walker.GetNextSiblingElement(child, out child) != 0) return;
                }
            }
        }
        // A program that closes, or does not answer.
        catch (Exception e) when (e is COMException or InvalidCastException or UnauthorizedAccessException or TimeoutException) { }
        return string.Join('\n', lines);
    }

    // The first methods of each interface, in the order of UIAutomationClient.h: the unused ones only keep the place.
    [ComImport, Guid("30cbe57d-d9d0-452a-ab13-7ac5ac4825ee"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomation
    {
        void CompareElements();
        void CompareRuntimeIds();
        void GetRootElement();
        [PreserveSig] int ElementFromHandle(nint window, out IUIAutomationElement element);
        void ElementFromPoint();
        void GetFocusedElement();
        void GetRootElementBuildCache();
        void ElementFromHandleBuildCache();
        void ElementFromPointBuildCache();
        void GetFocusedElementBuildCache();
        void CreateTreeWalker();
        [PreserveSig] int ControlViewWalker(out IUIAutomationTreeWalker walker);
    }

    [ComImport, Guid("4042c624-389c-4afc-a630-9df854a541fc"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationTreeWalker
    {
        void GetParentElement();
        [PreserveSig] int GetFirstChildElement(IUIAutomationElement element, out IUIAutomationElement? first);
        void GetLastChildElement();
        [PreserveSig] int GetNextSiblingElement(IUIAutomationElement element, out IUIAutomationElement? next);
    }

    [ComImport, Guid("d22108aa-8ac5-49a5-837b-37bbb3d7591e"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationElement
    {
        void SetFocus();
        void GetRuntimeId();
        void FindFirst();
        void FindAll();
        void FindFirstBuildCache();
        void FindAllBuildCache();
        void BuildUpdatedCache();
        [PreserveSig] int GetCurrentPropertyValue(int property, [MarshalAs(UnmanagedType.Struct)] out object value);
    }
}
