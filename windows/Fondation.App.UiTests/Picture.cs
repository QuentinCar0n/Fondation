using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;

namespace Fondation.App.UiTests;

/// <summary>A picture made for a test.</summary>
internal static class Picture
{
    public static byte[] Png(int width, int height)
    {
        using var image = new Bitmap(width, height);
        using (var g = Graphics.FromImage(image))
        {
            g.Clear(Color.FromArgb(38, 70, 83));
            using var bar = new SolidBrush(Color.FromArgb(233, 196, 106));
            for (var i = 0; i < 6; i++) g.FillRectangle(bar, 40 + i * width / 7, height - 60 - i * 40, width / 10, 40 + i * 40);
        }
        using var stream = new MemoryStream();
        image.Save(stream, ImageFormat.Png);
        return stream.ToArray();
    }
}

/// <summary>The text on the clipboard of Windows.</summary>
internal static class Clipboard
{
    private const uint Unicode = 13;

    public static void Clear()
    {
        if (!OpenClipboard(0)) return;
        EmptyClipboard();
        CloseClipboard();
    }

    public static string? Read()
    {
        if (!OpenClipboard(0)) return null;
        try
        {
            var data = GetClipboardData(Unicode);
            if (data == 0) return null;
            var at = GlobalLock(data);
            try { return Marshal.PtrToStringUni(at); }
            finally { GlobalUnlock(data); }
        }
        finally { CloseClipboard(); }
    }

    [DllImport("user32.dll")] private static extern bool OpenClipboard(nint owner);
    [DllImport("user32.dll")] private static extern bool EmptyClipboard();
    [DllImport("user32.dll")] private static extern bool CloseClipboard();
    [DllImport("user32.dll")] private static extern nint GetClipboardData(uint format);
    [DllImport("kernel32.dll")] private static extern nint GlobalLock(nint data);
    [DllImport("kernel32.dll")] private static extern bool GlobalUnlock(nint data);
}
