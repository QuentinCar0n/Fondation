using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using Fondation.App.Shell;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics.Imaging;
using Windows.Storage.Pickers;
using Windows.Storage.Streams;

namespace Fondation.App.Platform;

/// <summary>What a message does with files: File Explorer, the folder Downloads, the dialog "Save as", the clipboard.</summary>
internal static class WindowsFiles
{
    /// <summary>Selects the file in File Explorer; false when it is not on this PC.</summary>
    public static bool Reveal(string path)
    {
        path = Path.GetFullPath(path);
        if (!File.Exists(path) && !Directory.Exists(path)) return false;
        var start = new ProcessStartInfo("explorer.exe") { UseShellExecute = false };
        start.Arguments = $"/select,\"{path}\"";
        using var p = Process.Start(start);
        return true;
    }

    /// <summary>Windows Terminal in this folder, else PowerShell.</summary>
    public static void OpenTerminal(string? folder)
    {
        if (folder is null || !Directory.Exists(folder)) { Beep(); return; }
        foreach (var (program, arguments) in new[] { ("wt.exe", new[] { "-d", folder }), ("powershell.exe", ["-NoExit"]) })
        {
            try
            {
                using var p = Process.Start(new ProcessStartInfo(program, arguments) { UseShellExecute = true, WorkingDirectory = folder });
                return;
            }
            catch (System.ComponentModel.Win32Exception) { }
        }
        Beep();
    }

    /// <summary>A file of ours in the temporary folder: "annotated-1a2b3c4d.png".</summary>
    public static string Temporary(string name, string kind) => Path.Combine(Path.GetTempPath(), $"{name}-{Guid.NewGuid().ToString("N")[..8]}{kind}");

    /// <summary>Asks where, then writes. False: cancelled, or it could not.</summary>
    public static async Task<bool> SaveAsync(AppServices services, string name, byte[] data)
    {
        var kind = Path.GetExtension(name) is { Length: > 1 } k ? k : ".bin";
        var picker = new FileSavePicker { SuggestedStartLocation = PickerLocationId.Downloads, SuggestedFileName = Path.GetFileNameWithoutExtension(name) };
        picker.FileTypeChoices.Add(kind[1..].ToUpperInvariant(), [kind]);
        WinRT.Interop.InitializeWithWindow.Initialize(picker, services.MainWindowHandle());
        if ((await picker.PickSaveFileAsync())?.Path is not { } path) return false;
        try
        {
            await File.WriteAllBytesAsync(path, data);
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            services.Toasts.Show(ToastKind.Error, Texts.Markdown_SaveFailed, e.Message);
            return false;
        }
    }

    /// <summary>Writes in Downloads under a free name; the core names it "a (1).png". Null when it cannot.</summary>
    public static async Task<string?> DownloadAsync(string name, byte[] data)
    {
        try
        {
            var folder = Downloads();
            var free = Rust.TimelineDownloadName(name, [.. Directory.EnumerateFiles(folder).Select(f => Path.GetFileName(f)!)]);
            var path = Path.Combine(folder, free);
            await File.WriteAllBytesAsync(path, data);
            return path;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
    }

    /// <summary>The folder of the user, also when it was moved.</summary>
    private static string Downloads()
    {
        var id = new Guid("374DE290-123F-4565-9164-39C4925E467B");
        return SHGetKnownFolderPath(id, 0, 0, out var path) == 0 ? path : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
    }

    public static async Task<bool> CopyPictureAsync(byte[] data)
    {
        try
        {
            var stream = new InMemoryRandomAccessStream();
            await stream.WriteAsync(data.AsBuffer());
            stream.Seek(0);
            var package = new DataPackage();
            package.SetBitmap(RandomAccessStreamReference.CreateFromStream(stream));
            Clipboard.SetContent(package);
            Clipboard.Flush();
            return true;
        }
        catch (Exception e) when (e is COMException or UnauthorizedAccessException) { return false; }
    }

    public static async Task<bool> SavePngAsync(RenderTargetBitmap picture, string path)
    {
        try
        {
            var pixels = (await picture.GetPixelsAsync()).ToArray();
            using var stream = new InMemoryRandomAccessStream();
            var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream);
            encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, (uint)picture.PixelWidth, (uint)picture.PixelHeight, 96, 96, pixels);
            await encoder.FlushAsync();
            stream.Seek(0);
            var data = new byte[stream.Size];
            await stream.ReadAsync(data.AsBuffer(), (uint)stream.Size, InputStreamOptions.None);
            await File.WriteAllBytesAsync(path, data);
            return true;
        }
        catch (Exception e) when (e is COMException or IOException or UnauthorizedAccessException) { return false; }
    }

    /// <summary>The sound of a refusal.</summary>
    public static void Beep() => MessageBeep(0);

    [DllImport("user32.dll")]
    private static extern int MessageBeep(uint kind);

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern int SHGetKnownFolderPath(in Guid id, uint flags, nint token, [MarshalAs(UnmanagedType.LPWStr)] out string path);
}
