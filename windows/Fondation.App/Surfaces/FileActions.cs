using System.Runtime.InteropServices;
using Fondation.App.Platform;

namespace Fondation.App.Surfaces;

/// <summary>What Windows does with a file of the project that is on this PC (FileHostActions).</summary>
internal static class FileActions
{
    private const int Most = 12;

    /// <summary>A program that opens the file.</summary>
    public sealed record Program(string Name, bool IsDefault, Action Open);

    /// <summary>A copy in Downloads under a free name, shown in File Explorer.</summary>
    public static async Task DownloadAsync(AppServices services, string path)
    {
        try
        {
            if (await WindowsFiles.DownloadAsync(Path.GetFileName(path), await File.ReadAllBytesAsync(path)) is { } copy) WindowsFiles.Reveal(copy);
            else services.Toasts.Show(Shell.ToastKind.Error, Texts.Markdown_SaveFailed, "");
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { services.Toasts.Show(Shell.ToastKind.Error, Texts.Markdown_SaveFailed, e.Message); }
    }

    /// <summary>Asks where, then copies.</summary>
    public static async Task SaveAsync(AppServices services, string path)
    {
        try { await WindowsFiles.SaveAsync(services, Path.GetFileName(path), await File.ReadAllBytesAsync(path)); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { services.Toasts.Show(Shell.ToastKind.Error, Texts.Markdown_SaveFailed, e.Message); }
    }

    /// <summary>The programs Windows recommends for this kind of file, the usual one first.</summary>
    public static IReadOnlyList<Program> Apps(string path)
    {
        var kind = Path.GetExtension(path);
        if (kind.Length < 2) return [];
        var list = new List<Program>();
        var usual = new char[260];
        var length = (uint)usual.Length;
        // ASSOCSTR_FRIENDLYAPPNAME, without the "Pick an app" of a kind nobody opens (ASSOCF_INIT_IGNOREUNKNOWN).
        var first = AssocQueryString(0x400, 4, kind, null, usual, ref length) == 0 && length > 1 ? new string(usual, 0, (int)length - 1) : null;
        try
        {
            // ASSOC_FILTER_RECOMMENDED.
            if (SHAssocEnumHandlers(kind, 1, out var all) != 0) return [];
            while (all.Next(1, out var handler, out var got) == 0 && got == 1 && list.Count < Most)
            {
                if (handler.GetUIName(out var name) != 0 || string.IsNullOrEmpty(name) || list.Any(p => p.Name == name)) continue;
                list.Add(new Program(name, name == first, () => Invoke(handler, path)));
            }
        }
        catch (Exception e) when (e is COMException or InvalidCastException) { return []; }
        return [.. list.OrderByDescending(p => p.IsDefault)];
    }

    private static void Invoke(IAssocHandler handler, string path)
    {
        try
        {
            var item = SHCreateItemFromParsingName(path, 0, typeof(IShellItem).GUID);
            // BHID_DataObject.
            item.BindToHandler(0, new Guid("B8C0BD9F-ED24-455C-83E6-D5390C4FE8C4"), new Guid("0000010E-0000-0000-C000-000000000046"), out var data);
            handler.Invoke(data);
        }
        catch (Exception e) when (e is COMException or IOException or InvalidCastException) { WindowsFiles.Beep(); }
    }

    [DllImport("shlwapi.dll", CharSet = CharSet.Unicode, EntryPoint = "AssocQueryStringW")]
    private static extern int AssocQueryString(uint flags, uint what, string kind, string? verb, [Out] char[] text, ref uint length);

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern int SHAssocEnumHandlers(string kind, int filter, out IEnumAssocHandlers all);

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    private static extern IShellItem SHCreateItemFromParsingName(string path, nint context, in Guid id);

    [ComImport, Guid("973810AE-9599-4B88-9E4D-6EE98C9552DA"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IEnumAssocHandlers
    {
        [PreserveSig] int Next(uint count, out IAssocHandler handler, out uint got);
    }

    [ComImport, Guid("F04061AC-1659-4A3F-A954-775AA57FC083"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAssocHandler
    {
        [PreserveSig] int GetName([MarshalAs(UnmanagedType.LPWStr)] out string path);
        [PreserveSig] int GetUIName([MarshalAs(UnmanagedType.LPWStr)] out string name);
        [PreserveSig] int GetIconLocation([MarshalAs(UnmanagedType.LPWStr)] out string path, out int index);
        [PreserveSig] int IsRecommended();
        [PreserveSig] int MakeDefault([MarshalAs(UnmanagedType.LPWStr)] string description);
        void Invoke(nint data);
    }

    [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IShellItem
    {
        void BindToHandler(nint context, in Guid handler, in Guid id, out nint found);
    }
}
