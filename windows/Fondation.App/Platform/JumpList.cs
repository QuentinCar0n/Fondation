using System.Runtime.InteropServices;

namespace Fondation.App.Platform;

/// <summary>
/// The tasks on the button of the taskbar: New Chat, Settings. The app has no package, so this goes through
/// the shell's own interfaces rather than Windows.UI.StartScreen.
/// </summary>
internal static class JumpList
{
    public const string AppId = "Fondation.App";

    /// <summary>Title and command of each task; the app starts (or the running one is asked) with <c>--command</c>.</summary>
    public static void Set(string program, IReadOnlyList<(string Title, string Command)> tasks)
    {
        var list = (ICustomDestinationList)new DestinationList();
        list.SetAppID(AppId);
        var collection = typeof(IObjectArray).GUID;
        list.BeginList(out _, ref collection, out _);
        var links = (IObjectCollection)new EnumerableObjectCollection();
        foreach (var (title, command) in tasks)
        {
            var link = (IShellLinkW)new ShellLink();
            link.SetPath(program);
            link.SetArguments("--command " + command);
            link.SetIconLocation(program, 0);
            // PKEY_Title
            var key = new PropertyKey { Id = new Guid("F29F85E0-4FF9-1068-AB91-08002B27B3D9"), Pid = 2 };
            var value = new PropVariant { Type = 31, Pointer = Marshal.StringToCoTaskMemUni(title) };
            ((IPropertyStore)link).SetValue(ref key, ref value);
            ((IPropertyStore)link).Commit();
            Marshal.FreeCoTaskMem(value.Pointer);
            links.AddObject(link);
        }
        list.AddUserTasks((IObjectArray)links);
        list.CommitList();
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    public static extern int SetCurrentProcessExplicitAppUserModelID(string id);

    [StructLayout(LayoutKind.Sequential, Pack = 4)] private struct PropertyKey { public Guid Id; public uint Pid; }
    [StructLayout(LayoutKind.Sequential)] private struct PropVariant { public ushort Type, A, B, C; public nint Pointer, D; }

    [ComImport, Guid("77F10CF0-3DB5-4966-B520-B7C54FD35ED6")] private class DestinationList;
    [ComImport, Guid("2D3468C1-36A7-43B6-AC24-D3F02FD9607A")] private class EnumerableObjectCollection;
    [ComImport, Guid("00021401-0000-0000-C000-000000000046")] private class ShellLink;

    [ComImport, Guid("6332DEBF-87B5-4670-90C0-5E57B408A49E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ICustomDestinationList
    {
        void SetAppID([MarshalAs(UnmanagedType.LPWStr)] string id);
        void BeginList(out uint slots, ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object removed);
        void AppendCategory([MarshalAs(UnmanagedType.LPWStr)] string category, IObjectArray items);
        void AppendKnownCategory(int category);
        void AddUserTasks(IObjectArray tasks);
        void CommitList();
    }

    [ComImport, Guid("92CA9DCD-5622-4BBA-A805-5E9F541BD8C9"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IObjectArray
    {
        void GetCount(out uint count);
        void GetAt(uint index, ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object item);
    }

    [ComImport, Guid("5632B1A4-E38A-400A-928A-D4CD63230295"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IObjectCollection
    {
        void GetCount(out uint count);
        void GetAt(uint index, ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object item);
        void AddObject([MarshalAs(UnmanagedType.IUnknown)] object item);
    }

    [ComImport, Guid("000214F9-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IShellLinkW
    {
        void GetPath(nint file, int size, nint data, uint flags);
        void GetIDList(out nint list);
        void SetIDList(nint list);
        void GetDescription(nint name, int size);
        void SetDescription([MarshalAs(UnmanagedType.LPWStr)] string name);
        void GetWorkingDirectory(nint dir, int size);
        void SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string dir);
        void GetArguments(nint args, int size);
        void SetArguments([MarshalAs(UnmanagedType.LPWStr)] string args);
        void GetHotkey(out ushort key);
        void SetHotkey(ushort key);
        void GetShowCmd(out int show);
        void SetShowCmd(int show);
        void GetIconLocation(nint path, int size, out int index);
        void SetIconLocation([MarshalAs(UnmanagedType.LPWStr)] string path, int index);
        void SetRelativePath([MarshalAs(UnmanagedType.LPWStr)] string path, uint reserved);
        void Resolve(nint window, uint flags);
        void SetPath([MarshalAs(UnmanagedType.LPWStr)] string file);
    }

    [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IPropertyStore
    {
        void GetCount(out uint count);
        void GetAt(uint index, out PropertyKey key);
        void GetValue(ref PropertyKey key, out PropVariant value);
        void SetValue(ref PropertyKey key, ref PropVariant value);
        void Commit();
    }
}
