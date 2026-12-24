using System.Runtime.InteropServices;

namespace Fondation.App.Platform;

/// <summary>
/// A shortcut that works in every program: a combination through RegisterHotKey, or both Shift keys, which only a
/// hook of the keyboard can see. It has a thread of its own: a hook that waits for the UI would slow down the
/// keyboard of the whole PC. The hook keeps which Shift keys are held, nothing else.
/// </summary>
internal sealed class GlobalShortcut : IDisposable
{
    private const int HotKeyMessage = 0x312, QuitMessage = 0x12, Id = 0x464E; // "FN"
    private readonly Thread thread;
    private readonly ManualResetEventSlim ready = new();
    private uint threadId;
    private int error;

    private GlobalShortcut(uint modifiers, uint key, Action pressed)
    {
        thread = new Thread(() => Run(modifiers, key, pressed)) { IsBackground = true, Name = "global shortcut" };
        thread.Start();
        ready.Wait();
    }

    /// <summary>Both Shift keys together. Null: Windows refused the hook; its code is in <paramref name="error"/>.</summary>
    public static GlobalShortcut? BothShift(Action pressed, out int error) => Make(0, 0, pressed, out error);

    /// <summary>Null when another program has it (1409) or Windows refuses it.</summary>
    /// <param name="modifiers">1 Alt, 2 Ctrl, 4 Shift, 8 Windows.</param>
    /// <param name="pressed">Called on the thread of the shortcut.</param>
    public static GlobalShortcut? Combination(uint modifiers, uint key, Action pressed, out int error) => Make(modifiers, key, pressed, out error);

    private static GlobalShortcut? Make(uint modifiers, uint key, Action pressed, out int error)
    {
        var made = new GlobalShortcut(modifiers, key, pressed);
        error = made.error;
        if (error == 0) return made;
        made.Dispose();
        return null;
    }

    public void Dispose()
    {
        PostThreadMessage(threadId, QuitMessage, 0, 0);
        thread.Join(TimeSpan.FromSeconds(2));
    }

    private void Run(uint modifiers, uint key, Action pressed)
    {
        threadId = GetCurrentThreadId();
        // The queue must be there before anyone posts to it.
        PeekMessage(out _, 0, 0, 0, 0);
        nint hook = 0;
        HookProc? proc = null;
        if (key == 0)
        {
            bool left = false, right = false, told = false;
            proc = (code, message, data) =>
            {
                if (code >= 0)
                {
                    var down = message is 0x100 or 0x104;
                    switch (Marshal.ReadInt32(data))
                    {
                        case 0xA0: left = down; break;
                        case 0xA1: right = down; break;
                        // Another key: the hands are typing, not calling.
                        default: if (down) told = true; break;
                    }
                    if (!left && !right) told = false;
                    if (left && right && !told) { told = true; ThreadPool.QueueUserWorkItem(_ => pressed()); }
                }
                return CallNextHookEx(0, code, message, data);
            };
            hook = SetWindowsHookEx(13, proc, GetModuleHandle(null), 0);
            if (hook == 0) error = Marshal.GetLastWin32Error() is var e and not 0 ? e : -1;
        }
        // 0x4000: once for a key that is held.
        else if (!RegisterHotKey(0, Id, modifiers | 0x4000, key)) error = Marshal.GetLastWin32Error() is var e and not 0 ? e : -1;
        ready.Set();
        if (error != 0) return;
        while (GetMessage(out var m, 0, 0, 0) > 0) if (m.Message == HotKeyMessage) pressed();
        if (hook != 0) UnhookWindowsHookEx(hook); else UnregisterHotKey(0, Id);
        GC.KeepAlive(proc);
    }

    private delegate nint HookProc(int code, nint message, nint data);

    [StructLayout(LayoutKind.Sequential)]
    private struct Msg { public nint Window; public uint Message; public nint W, L; public uint Time; public int X, Y; }

    [DllImport("user32.dll", SetLastError = true)] private static extern bool RegisterHotKey(nint window, int id, uint modifiers, uint key);
    [DllImport("user32.dll")] private static extern bool UnregisterHotKey(nint window, int id);
    [DllImport("user32.dll", SetLastError = true, EntryPoint = "SetWindowsHookExW")] private static extern nint SetWindowsHookEx(int kind, HookProc proc, nint module, uint thread);
    [DllImport("user32.dll")] private static extern bool UnhookWindowsHookEx(nint hook);
    [DllImport("user32.dll")] private static extern nint CallNextHookEx(nint hook, int code, nint message, nint data);
    [DllImport("user32.dll", EntryPoint = "GetMessageW")] private static extern int GetMessage(out Msg message, nint window, uint from, uint to);
    [DllImport("user32.dll", EntryPoint = "PeekMessageW")] private static extern bool PeekMessage(out Msg message, nint window, uint from, uint to, uint remove);
    [DllImport("user32.dll", EntryPoint = "PostThreadMessageW")] private static extern bool PostThreadMessage(uint thread, uint message, nint w, nint l);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, EntryPoint = "GetModuleHandleW")] private static extern nint GetModuleHandle(string? name);
}
