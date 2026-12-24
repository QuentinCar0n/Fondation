using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Threading.Channels;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.Web.WebView2.Core;
using Windows.Graphics.Imaging;
using Windows.Media.Core;
using Windows.Media.MediaProperties;
using Windows.Media.Transcoding;
using Windows.Storage;
using Windows.Storage.Streams;

namespace Fondation.App.BrowserViews;

/// <summary>
/// Films a page in an MP4 (BrowserRecorder): one picture of the page at a time, at its place on the clock, H.264 by the
/// encoder of Windows.
/// </summary>
internal sealed class PageRecorder
{
    private sealed record Frame(IBuffer Pixels, TimeSpan At);

    private readonly CoreWebView2 core;
    private readonly uint width, height;
    private readonly Channel<Frame> frames = Channel.CreateBounded<Frame>(4);
    private readonly CancellationTokenSource stop = new();
    private readonly Action<string> log;
    private Task encoding = Task.CompletedTask, filming = Task.CompletedTask;
    private Frame? last;
    private int count;

    private PageRecorder(CoreWebView2 core, uint width, uint height, Action<string> log) => (this.core, this.width, this.height, this.log) = (core, width, height, log);

    /// <summary>Null: there is no page, or Windows cannot encode.</summary>
    public static async Task<PageRecorder?> StartAsync(CoreWebView2 core, double width, double height, string file, int rate, Action<string> log)
    {
        if (Rust.BrowserRecordingSize(width, height) is not { } size) return null;
        var r = new PageRecorder(core, size.width, size.height, log);
        try
        {
            var raw = VideoEncodingProperties.CreateUncompressed(MediaEncodingSubtypes.Bgra8, r.width, r.height);
            (raw.FrameRate.Numerator, raw.FrameRate.Denominator) = ((uint)rate, 1);
            var source = new MediaStreamSource(new VideoStreamDescriptor(raw)) { BufferTime = TimeSpan.Zero, CanSeek = false };
            source.Starting += (_, e) => e.Request.SetActualStartPosition(TimeSpan.Zero);
            source.SampleRequested += r.Give;
            var profile = MediaEncodingProfile.CreateMp4(VideoEncodingQuality.HD1080p);
            profile.Audio = null;
            (profile.Video.Width, profile.Video.Height) = (r.width, r.height);
            (profile.Video.FrameRate.Numerator, profile.Video.FrameRate.Denominator) = ((uint)rate, 1);
            profile.Video.Bitrate = Math.Clamp(r.width * r.height * 4, 2_000_000, 20_000_000);
            var folder = await StorageFolder.GetFolderFromPathAsync(Path.GetDirectoryName(file)!);
            var into = await folder.CreateFileAsync(Path.GetFileName(file), CreationCollisionOption.ReplaceExisting);
            var stream = await into.OpenAsync(FileAccessMode.ReadWrite);
            var ready = await new MediaTranscoder { HardwareAccelerationEnabled = true }.PrepareMediaStreamSourceTranscodeAsync(source, stream, profile);
            if (!ready.CanTranscode) { stream.Dispose(); await into.DeleteAsync(); log($"recording: {ready.FailureReason}"); return null; }
            // The first picture at once.
            r.filming = r.FilmAsync(rate);
            r.encoding = EncodeAsync(ready, stream);
            return r;
        }
        catch (Exception e) when (e is COMException or IOException or UnauthorizedAccessException or ArgumentException) { log($"recording: {e.GetType().Name} {e.HResult:X8}"); return null; }
    }

    private static async Task EncodeAsync(PrepareTranscodeResult ready, IRandomAccessStream stream)
    {
        using (stream) await ready.TranscodeAsync();
    }

    /// <summary>The pictures of the page are taken on the UI thread, their pixels are made on another.</summary>
    private async Task FilmAsync(int rate)
    {
        var clock = Stopwatch.StartNew();
        var pace = TimeSpan.FromSeconds(1.0 / rate);
        try
        {
            while (!stop.IsCancellationRequested)
            {
                var at = clock.Elapsed;
                using var picture = new InMemoryRandomAccessStream();
                await core.CapturePreviewAsync(CoreWebView2CapturePreviewImageFormat.Jpeg, picture);
                var pixels = await Task.Run(() => PixelsAsync(picture));
                await frames.Writer.WriteAsync(new(pixels, at), stop.Token);
                count++;
                var left = pace - (clock.Elapsed - at);
                if (left > TimeSpan.Zero) await Task.Delay(left, stop.Token);
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception e) when (e is COMException or InvalidOperationException) { log($"recording: {e.HResult:X8}"); }
        finally { frames.Writer.TryComplete(); }
    }

    private async Task<IBuffer> PixelsAsync(IRandomAccessStream picture)
    {
        picture.Seek(0);
        var decoder = await BitmapDecoder.CreateAsync(picture);
        // The pane may change its size while it is filmed; the film keeps its own.
        var fit = new BitmapTransform { ScaledWidth = width, ScaledHeight = height, InterpolationMode = BitmapInterpolationMode.Fant };
        var data = await decoder.GetPixelDataAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Ignore, fit, ExifOrientationMode.IgnoreExifOrientation, ColorManagementMode.DoNotColorManage);
        return data.DetachPixelData().AsBuffer();
    }

    private async void Give(MediaStreamSource source, MediaStreamSourceSampleRequestedEventArgs e)
    {
        var wait = e.Request.GetDeferral();
        try
        {
            if (await frames.Reader.WaitToReadAsync() && frames.Reader.TryRead(out var f))
            {
                last = f;
                e.Request.Sample = MediaStreamSample.CreateFromBuffer(f.Pixels, f.At);
            }
            // Without a sample the film ends.
        }
        catch (Exception x) when (x is COMException or InvalidOperationException) { log($"recording: {x.HResult:X8}"); }
        finally { wait.Complete(); }
    }

    /// <summary>False: nothing was filmed, or the file could not be made.</summary>
    public async Task<bool> StopAsync()
    {
        stop.Cancel();
        try
        {
            await filming;
            await encoding;
        }
        catch (Exception e) when (e is COMException or IOException or OperationCanceledException) { log($"recording: {e.HResult:X8}"); return false; }
        return count > 0 && last is not null;
    }

    /// <summary>The picture with the drawing over it, at the size of the picture.</summary>
    public static async Task<byte[]?> OverAsync(byte[] png, UIElement drawing)
    {
        try
        {
            using var under = await DecodeAsync(png);
            var render = new RenderTargetBitmap();
            await render.RenderAsync(drawing);
            if (render.PixelWidth == 0) return png;
            var top = (await render.GetPixelsAsync()).ToArray();
            using var ink = SoftwareBitmap.CreateCopyFromBuffer(top.AsBuffer(), BitmapPixelFormat.Bgra8, render.PixelWidth, render.PixelHeight, BitmapAlphaMode.Premultiplied);
            using var scaled = await ScaleAsync(ink, under.PixelWidth, under.PixelHeight);
            var (w, h) = (under.PixelWidth, under.PixelHeight);
            byte[] a = new byte[w * h * 4], b = new byte[w * h * 4];
            under.CopyToBuffer(a.AsBuffer());
            scaled.CopyToBuffer(b.AsBuffer());
            for (var i = 0; i < a.Length; i += 4)
            {
                var clear = 255 - b[i + 3];
                if (clear == 255) continue;
                for (var c = 0; c < 4; c++) a[i + c] = (byte)Math.Min(255, b[i + c] + a[i + c] * clear / 255);
            }
            using var both = SoftwareBitmap.CreateCopyFromBuffer(a.AsBuffer(), BitmapPixelFormat.Bgra8, w, h, BitmapAlphaMode.Premultiplied);
            using var stream = new InMemoryRandomAccessStream();
            var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream);
            encoder.SetSoftwareBitmap(both);
            await encoder.FlushAsync();
            return await WebPage.Bytes(stream);
        }
        catch (Exception e) when (e is COMException or ArgumentException) { return null; }
    }

    private static async Task<SoftwareBitmap> DecodeAsync(byte[] png)
    {
        using var stream = new InMemoryRandomAccessStream();
        await stream.WriteAsync(png.AsBuffer());
        stream.Seek(0);
        return await (await BitmapDecoder.CreateAsync(stream)).GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied);
    }

    private static async Task<SoftwareBitmap> ScaleAsync(SoftwareBitmap from, int width, int height)
    {
        using var stream = new InMemoryRandomAccessStream();
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream);
        encoder.SetSoftwareBitmap(from);
        await encoder.FlushAsync();
        stream.Seek(0);
        var fit = new BitmapTransform { ScaledWidth = (uint)width, ScaledHeight = (uint)height, InterpolationMode = BitmapInterpolationMode.Fant };
        return await (await BitmapDecoder.CreateAsync(stream)).GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, fit, ExifOrientationMode.IgnoreExifOrientation, ColorManagementMode.DoNotColorManage);
    }
}
