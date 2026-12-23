using System.Diagnostics;
using System.Runtime.InteropServices;
using Windows.ApplicationModel.DataTransfer;

namespace Fondation.App.Platform;

/// <summary>What the model asks of Windows.</summary>
internal sealed class WindowsPlatform(Action<string> log) : IPlatform
{
    /// <summary>Set by the window.</summary>
    public Action QuitNow { get; set; } = () => { };
    public Action<bool> FocusPane { get; set; } = _ => { };

    public bool Copy(string text)
    {
        try
        {
            var data = new DataPackage();
            data.SetText(text);
            Clipboard.SetContent(data);
            Clipboard.Flush();
            return true;
        }
        // Another program holds the clipboard.
        catch (Exception e) when (e is COMException or UnauthorizedAccessException) { log($"clipboard: {e.HResult:X8}"); return false; }
    }

    /// <summary>Only an address of the web or of mail: anything else could start a program.</summary>
    public void OpenLink(string url)
    {
        if (Uri.TryCreate(url, UriKind.Absolute, out var u) && u.Scheme is "http" or "https" or "mailto") Open(u.AbsoluteUri);
        else log("a link of another kind was not opened");
    }

    public bool OpenFile(string path) => Open(path);

    public void Quit() => QuitNow();

    public void MoveFocus(bool forward) => FocusPane(forward);

    private bool Open(string what)
    {
        try
        {
            using var p = Process.Start(new ProcessStartInfo(what) { UseShellExecute = true });
            return true;
        }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or FileNotFoundException) { log($"not opened: {e.Message}"); return false; }
    }
}

/// <summary>Keeps the PC awake while an agent works; <c>powercfg /requests</c> shows why.</summary>
internal sealed partial class AwakeRequest(string reason) : IDisposable
{
    private nint handle;
    private bool on;

    public void Set(bool awake)
    {
        if (awake == on) return;
        if (handle == 0)
        {
            var context = new ReasonContext { Version = 0, Flags = 1, Reason = reason };
            handle = PowerCreateRequest(ref context);
            if (handle is 0 or -1) { handle = 0; return; }
        }
        // PowerRequestSystemRequired: the screen may go dark.
        if (awake) PowerSetRequest(handle, 1); else PowerClearRequest(handle, 1);
        on = awake;
    }

    public void Dispose()
    {
        Set(false);
        if (handle != 0) CloseHandle(handle);
        handle = 0;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct ReasonContext
    {
        public uint Version, Flags;
        [MarshalAs(UnmanagedType.LPWStr)] public string Reason;
        // The union of the structure is larger than one pointer.
        private readonly nint a, b;
    }

    [DllImport("kernel32.dll")] private static extern nint PowerCreateRequest(ref ReasonContext context);
    [DllImport("kernel32.dll")] private static extern bool PowerSetRequest(nint request, int type);
    [DllImport("kernel32.dll")] private static extern bool PowerClearRequest(nint request, int type);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(nint handle);
}
