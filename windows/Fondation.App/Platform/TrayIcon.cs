using System.Runtime.InteropServices;
using Fondation.App.Commands;

namespace Fondation.App.Platform;

/// <summary>
/// The icon beside the clock, in place of the menu bar extra of the Mac: a click opens the window, the right
/// button a menu. An area adds its lines with <c>AppServices.TrayItems</c>.
/// </summary>
internal sealed partial class TrayIcon : IDisposable
{
    private const uint Message = 0x8000 + 1, Id = 1;
    private const uint Add = 0, Modify = 1, Delete = 2, SetVersion = 4;
    private readonly nint window, icon;
    private readonly SubclassProc proc;
    private readonly uint taskbarCreated = RegisterWindowMessageW("TaskbarCreated");
    private readonly Func<IReadOnlyList<MenuEntry>> items;
    private readonly Action<string> run;
    private readonly Action open;

    public TrayIcon(nint window, string iconFile, Func<IReadOnlyList<MenuEntry>> items, Action<string> run, Action open)
    {
        (this.window, this.items, this.run, this.open) = (window, items, run, open);
        icon = LoadImageW(0, iconFile, 1, GetSystemMetrics(49), GetSystemMetrics(50), 0x10);
        // Kept in a field: the window calls it for as long as it lives.
        proc = Proc;
        SetWindowSubclass(window, proc, 1, 0);
        Shown = Put(Add);
    }

    /// <summary>False when Windows has no place for it: closing the window must then end the app.</summary>
    public bool Shown { get; private set; }

    /// <summary>A bubble from the icon.</summary>
    public void Tell(string title, string text)
    {
        var data = Data();
        data.uFlags |= 0x10;
        data.szInfoTitle = title;
        data.szInfo = text;
        data.dwInfoFlags = 4;
        data.hBalloonIcon = icon;
        Shell_NotifyIconW(Modify, ref data);
    }

    public void Dispose()
    {
        Put(Delete);
        RemoveWindowSubclass(window, proc, 1);
        if (icon != 0) DestroyIcon(icon);
    }

    private NotifyIconData Data() => new()
    {
        cbSize = (uint)Marshal.SizeOf<NotifyIconData>(), hWnd = window, uID = Id, uFlags = 1 | 2 | 4 | 0x80, uCallbackMessage = Message, hIcon = icon, szTip = "Fondation", uVersion = 4,
        szInfo = "", szInfoTitle = "",
    };

    private bool Put(uint what)
    {
        var data = Data();
        if (!Shell_NotifyIconW(what, ref data)) return false;
        if (what == Add) Shell_NotifyIconW(SetVersion, ref data);
        return true;
    }

    private nint Proc(nint hwnd, uint message, nint w, nint l, nuint id, nuint data)
    {
        // Explorer started again: its icons are gone.
        if (message == taskbarCreated) Shown = Put(Add);
        if (message == Message)
        {
            switch ((uint)(l & 0xFFFF))
            {
                case 0x0400 or 0x0401: open(); break; // selected by the mouse or the keyboard
                case 0x007B: Menu((short)(w & 0xFFFF), (short)(w >> 16 & 0xFFFF)); break; // WM_CONTEXTMENU
                case 0x0405: open(); break; // the bubble was clicked
            }
            return 0;
        }
        return DefSubclassProc(hwnd, message, w, l);
    }

    private void Menu(int x, int y)
    {
        var commands = new List<string>();
        var menu = Build(items(), commands);
        // Without the foreground the menu stays when the user clicks elsewhere.
        SetForegroundWindow(window);
        var chosen = TrackPopupMenuEx(menu, 0x100 | 0x2 | 0x80, x, y, window, 0);
        DestroyMenu(menu);
        if (chosen > 0) run(commands[(int)chosen - 1]);
    }

    private static nint Build(IReadOnlyList<MenuEntry> entries, List<string> commands)
    {
        var menu = CreatePopupMenu();
        foreach (var e in entries)
        {
            if (e.IsSeparator) AppendMenuW(menu, 0x800, 0, null);
            else if (e.Items is { } sub) AppendMenuW(menu, 0x10, (nuint)Build(sub, commands), e.Title);
            else
            {
                commands.Add(e.Command!);
                AppendMenuW(menu, 0, (nuint)commands.Count, e.Title.Replace("&", "&&"));
            }
        }
        return menu;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NotifyIconData
    {
        public uint cbSize;
        public nint hWnd;
        public uint uID, uFlags, uCallbackMessage;
        public nint hIcon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string szTip;
        public uint dwState, dwStateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string szInfo;
        public uint uVersion;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string szInfoTitle;
        public uint dwInfoFlags;
        public Guid guidItem;
        public nint hBalloonIcon;
    }

    private delegate nint SubclassProc(nint hwnd, uint message, nint w, nint l, nuint id, nuint data);

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)] private static extern bool Shell_NotifyIconW(uint message, ref NotifyIconData data);
    [DllImport("comctl32.dll")] private static extern bool SetWindowSubclass(nint hwnd, SubclassProc proc, nuint id, nuint data);
    [DllImport("comctl32.dll")] private static extern bool RemoveWindowSubclass(nint hwnd, SubclassProc proc, nuint id);
    [DllImport("comctl32.dll")] private static extern nint DefSubclassProc(nint hwnd, uint message, nint w, nint l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern uint RegisterWindowMessageW(string name);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern nint LoadImageW(nint instance, string name, uint type, int w, int h, uint flags);
    [DllImport("user32.dll")] private static extern bool DestroyIcon(nint icon);
    [DllImport("user32.dll")] private static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(nint hwnd);
    [DllImport("user32.dll")] private static extern nint CreatePopupMenu();
    [DllImport("user32.dll")] private static extern bool DestroyMenu(nint menu);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool AppendMenuW(nint menu, uint flags, nuint id, string? text);
    [DllImport("user32.dll")] private static extern nint TrackPopupMenuEx(nint menu, uint flags, int x, int y, nint hwnd, nint parameters);
}
