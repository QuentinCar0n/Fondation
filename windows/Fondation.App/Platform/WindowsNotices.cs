using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Fondation.App.Notices;
using Microsoft.Windows.AppNotifications;
using Microsoft.Windows.AppNotifications.Builder;
using uniffi.fondation_client_core;

namespace Fondation.App.Platform;

/// <summary>
/// The notifications of Windows, the number on the icon of the taskbar, the sound, and the owner of the PC. The app has
/// no package: Windows starts it again when a notification is clicked after it ended.
/// </summary>
internal sealed class WindowsNotices : INoticeSystem, IDisposable
{
    private static readonly TimeSpan IdleAway = TimeSpan.FromSeconds(120);
    private readonly AppServices services;
    private readonly bool registered;
    private uint badge;

    public WindowsNotices(AppServices services)
    {
        this.services = services;
        // An app that runs as an administrator gets no notifications.
        if (!AppNotificationManager.IsSupported()) return;
        try
        {
            var manager = AppNotificationManager.Default;
            manager.NotificationInvoked += (_, e) => { var a = new Dictionary<string, string>(e.Arguments); services.Post(() => Invoked(a)); };
            manager.Register("Fondation", new Uri(Path.Combine(AppContext.BaseDirectory, "Assets", "Fondation.ico")));
            registered = true;
        }
        catch (Exception e) when (e is COMException or UnauthorizedAccessException or InvalidOperationException) { services.Log($"notifications: {e.HResult:X8}"); }
    }

    public bool Allowed
    {
        get
        {
            if (!registered) return false;
            try { return AppNotificationManager.Default.Setting == AppNotificationSetting.Enabled; }
            catch (COMException) { return false; }
        }
    }

    public bool Active => services.InFront && Idle < IdleAway;

    private static TimeSpan Idle
    {
        get
        {
            var last = new LastInput { Size = (uint)Marshal.SizeOf<LastInput>() };
            return GetLastInputInfo(ref last) ? TimeSpan.FromMilliseconds(unchecked((uint)Environment.TickCount - last.Time)) : TimeSpan.Zero;
        }
    }

    void INoticeSystem.Show(SystemNotice n, IReadOnlyList<SystemNoticeButton> buttons)
    {
        if (!registered) return;
        var builder = new AppNotificationBuilder().AddArgument("notice", n.id).AddArgument("thread", n.threadId ?? "").AddText(n.title).AddText(n.body)
            .SetTag(Tag(n.id)).SetGroup("notices");
        // A request stays on the screen until somebody answers; without a button Windows does not allow it.
        if (n.interruption == NoticeInterruption.TimeSensitive)
        {
            builder.SetScenario(AppNotificationScenario.Reminder);
            if (buttons.Count == 0) builder.AddButton(new AppNotificationButton(Texts.Notice_Open).AddArgument("notice", n.id).AddArgument("thread", n.threadId ?? ""));
        }
        foreach (var b in buttons) builder.AddButton(new AppNotificationButton(b.title).AddArgument("notice", n.id).AddArgument("request", "1").AddArgument("button", b.identifier));
        if (buttons.Count > 0) builder.AddArgument("request", "1");
        if (n.sound) builder.SetAudioEvent(AppNotificationSoundEvent.Default); else builder.MuteAudio();
        Try(() => AppNotificationManager.Default.Show(builder.BuildNotification()));
    }

    public void Withdraw(IReadOnlyList<string> ids)
    {
        if (!registered) return;
        foreach (var id in ids) Try(() => _ = AppNotificationManager.Default.RemoveByTagAndGroupAsync(Tag(id), "notices"));
    }

    /// <summary>Windows takes 64 characters at most.</summary>
    private static string Tag(string id) => id.Length <= 64 ? id : Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(id)));

    private void Invoked(Dictionary<string, string> a)
    {
        if (services.Notices is not { } notices || !a.TryGetValue("notice", out var id)) return;
        if (!a.ContainsKey("request")) { notices.OpenFromSystem(id, a.GetValueOrDefault("thread")); return; }
        if (!notices.Requests.FromSystem(id, a.GetValueOrDefault("button"))) return;
        BringToFront();
        notices.ShowInbox(true);
    }

    public void PlaySound() => PlaySoundW("Notification.Default", 0, 0x10000 | 0x1 | 0x2);

    public void OpenSettings() => Try(() => _ = Windows.System.Launcher.LaunchUriAsync(new Uri("ms-settings:notifications")));

    public void BringToFront() => services.Commands.Run("window.show");

    public async Task<bool> ConfirmOwnerAsync(string reason)
    {
        try
        {
            // "Fondation wants to approve ..." as Touch ID says it on the Mac.
            return await Windows.Security.Credentials.UI.UserConsentVerifierInterop.RequestVerificationForWindowAsync(services.MainWindowHandle(), Texts.Notice_Confirm.Fill(("reason", reason)))
                == Windows.Security.Credentials.UI.UserConsentVerificationResult.Verified;
        }
        catch (Exception e) when (e is COMException or InvalidCastException or UnauthorizedAccessException) { services.Log($"owner not asked: {e.HResult:X8}"); return false; }
    }

    // The number on the icon

    public void Badge(uint count)
    {
        if (count == badge) return;
        badge = count;
        DrawBadge();
    }

    /// <summary>Again when Explorer, or the window, made the button of the taskbar.</summary>
    public void DrawBadge()
    {
        var window = services.MainWindowHandle();
        if (window == 0) return;
        var icon = badge == 0 ? 0 : BadgeIcon.Make(badge > 99 ? "99" : badge.ToString());
        Try(() =>
        {
            var bar = (ITaskbarList3)new TaskbarList();
            bar.HrInit();
            bar.SetOverlayIcon(window, icon, badge == 0 ? "" : Texts.Notice_UnreadCount.Fill(("n", badge)));
            Marshal.ReleaseComObject(bar);
        });
        if (icon != 0) DestroyIcon(icon);
    }

    public void Dispose()
    {
        if (registered) Try(AppNotificationManager.Default.Unregister);
    }

    private void Try(Action act)
    {
        try { act(); }
        catch (Exception e) when (e is COMException or InvalidCastException or ArgumentException or InvalidOperationException) { services.Log($"notification: {e.HResult:X8}"); }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct LastInput { public uint Size, Time; }

    [DllImport("user32.dll")] private static extern bool GetLastInputInfo(ref LastInput info);
    [DllImport("user32.dll")] private static extern bool DestroyIcon(nint icon);
    [DllImport("winmm.dll", CharSet = CharSet.Unicode)] private static extern bool PlaySoundW(string name, nint module, uint flags);

    [ComImport, Guid("56FDF344-FD6D-11d0-958A-006097C9A090"), ClassInterface(ClassInterfaceType.None)]
    private class TaskbarList;

    [ComImport, Guid("ea1afb91-9e28-4b86-90e9-9e9f8a5eefaf"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ITaskbarList3
    {
        void HrInit();
        void AddTab(nint window);
        void DeleteTab(nint window);
        void ActivateTab(nint window);
        void SetActiveAlt(nint window);
        void MarkFullscreenWindow(nint window, [MarshalAs(UnmanagedType.Bool)] bool full);
        void SetProgressValue(nint window, ulong done, ulong total);
        void SetProgressState(nint window, int state);
        void RegisterTab(nint tab, nint window);
        void UnregisterTab(nint tab);
        void SetTabOrder(nint tab, nint before);
        void SetTabActive(nint tab, nint window, uint reserved);
        void ThumbBarAddButtons(nint window, uint count, nint buttons);
        void ThumbBarUpdateButtons(nint window, uint count, nint buttons);
        void ThumbBarSetImageList(nint window, nint list);
        void SetOverlayIcon(nint window, nint icon, [MarshalAs(UnmanagedType.LPWStr)] string description);
    }
}

/// <summary>A red round with a number, for the corner of the icon in the taskbar.</summary>
internal static class BadgeIcon
{
    private const int Size = 32, Red = 0x1000B0; // 0x00BBGGRR of #B00010

    public static nint Make(string text)
    {
        var header = new BitmapInfo { Size = 40, Width = Size, Height = -Size, Planes = 1, Bits = 32 };
        var screen = CreateCompatibleDC(0);
        var color = CreateDIBSection(screen, ref header, 0, out var bits, 0, 0);
        var before = SelectObject(screen, color);
        var brush = CreateSolidBrush(Red);
        var pen = CreatePen(5, 0, 0);
        var font = CreateFontW(text.Length > 1 ? -19 : -23, 0, 0, 0, 700, 0, 0, 0, 1, 0, 0, 3, 0, "Segoe UI");
        SelectObject(screen, brush);
        SelectObject(screen, pen);
        Ellipse(screen, 0, 0, Size + 1, Size + 1);
        SelectObject(screen, font);
        SetBkMode(screen, 1);
        SetTextColor(screen, 0xFFFFFF);
        var all = new Rect { Right = Size, Bottom = Size };
        DrawTextW(screen, text, text.Length, ref all, 0x1 | 0x4 | 0x20);
        GdiFlush();
        // GDI leaves the opacity at zero: inside the round everything is opaque.
        for (var y = 0; y < Size; y++)
        {
            for (var x = 0; x < Size; x++)
            {
                var (dx, dy) = (x - (Size - 1) / 2.0, y - (Size - 1) / 2.0);
                var opacity = Math.Clamp(Size / 2.0 - Math.Sqrt(dx * dx + dy * dy), 0, 1);
                var at = bits + (y * Size + x) * 4;
                var pixel = (uint)Marshal.ReadInt32(at);
                if (pixel == 0 && opacity > 0) pixel = 0xB00010;
                uint Part(int shift) => (uint)((pixel >> shift & 0xFF) * opacity) << shift;
                Marshal.WriteInt32(at, (int)((uint)(255 * opacity) << 24 | Part(16) | Part(8) | Part(0)));
            }
        }
        SelectObject(screen, before);
        var mask = CreateBitmap(Size, Size, 1, 1, new byte[Size * Size / 8]);
        var info = new IconInfo { Icon = true, Mask = mask, Color = color };
        var icon = CreateIconIndirect(ref info);
        DeleteDC(screen);
        foreach (var o in new[] { color, mask, brush, pen, font }) DeleteObject(o);
        return icon;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapInfo
    {
        public uint Size;
        public int Width, Height;
        public ushort Planes, Bits;
        public uint Compression, ImageSize;
        public int XPels, YPels;
        public uint Used, Important, Colors;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Rect { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    private struct IconInfo
    {
        [MarshalAs(UnmanagedType.Bool)] public bool Icon;
        public int X, Y;
        public nint Mask, Color;
    }

    [DllImport("gdi32.dll")] private static extern nint CreateCompatibleDC(nint dc);
    [DllImport("gdi32.dll")] private static extern bool DeleteDC(nint dc);
    [DllImport("gdi32.dll")] private static extern nint CreateDIBSection(nint dc, ref BitmapInfo info, uint usage, out nint bits, nint section, uint offset);
    [DllImport("gdi32.dll")] private static extern nint SelectObject(nint dc, nint o);
    [DllImport("gdi32.dll")] private static extern bool DeleteObject(nint o);
    [DllImport("gdi32.dll")] private static extern nint CreateSolidBrush(int color);
    [DllImport("gdi32.dll")] private static extern nint CreatePen(int style, int width, int color);
    [DllImport("gdi32.dll", CharSet = CharSet.Unicode)] private static extern nint CreateFontW(int height, int width, int escapement, int orientation, int weight, uint italic, uint underline, uint strike, uint charset, uint precision, uint clip, uint quality, uint pitch, string face);
    [DllImport("gdi32.dll")] private static extern bool Ellipse(nint dc, int left, int top, int right, int bottom);
    [DllImport("gdi32.dll")] private static extern int SetBkMode(nint dc, int mode);
    [DllImport("gdi32.dll")] private static extern int SetTextColor(nint dc, int color);
    [DllImport("gdi32.dll")] private static extern bool GdiFlush();
    [DllImport("gdi32.dll")] private static extern nint CreateBitmap(int width, int height, uint planes, uint bits, byte[] data);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int DrawTextW(nint dc, string text, int length, ref Rect at, uint format);
    [DllImport("user32.dll")] private static extern nint CreateIconIndirect(ref IconInfo info);
}
