using System.Collections.Concurrent;
using System.Drawing;
using System.Drawing.Imaging;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;

namespace Fondation.App.UiTests;

/// <summary>
/// Between the app and its real daemon: every route goes through, but those of the devices, which a daemon of Windows does
/// not have. Two devices of Android with pictures that are drawn here. On the loopback only; it ends with the test.
/// </summary>
internal sealed class FakeDevices : IDisposable
{
    private const string Routes = "/api/devices";
    private readonly TcpListener listener = new(IPAddress.Loopback, 0);
    private readonly int daemon;
    private readonly ConcurrentDictionary<string, bool> on = new() { ["pixel"] = true, ["tablet"] = false };
    private int frame;

    /// <summary>What was asked of the devices: "POST pixel/input {...}".</summary>
    public ConcurrentQueue<string> Asked { get; } = [];
    public Uri Url { get; }

    /// <summary>The tools that touch a device are there.</summary>
    public bool Tools { get; set; } = true;

    /// <summary>The next action fails with this.</summary>
    public string? Fails { get; set; }

    public FakeDevices(int daemonPort)
    {
        daemon = daemonPort;
        listener.Start();
        Url = new Uri($"http://127.0.0.1:{((IPEndPoint)listener.LocalEndpoint).Port}");
        _ = ServeAsync();
    }

    private async Task ServeAsync()
    {
        try { while (true) _ = OneAsync(await listener.AcceptTcpClientAsync()); }
        catch (Exception e) when (e is SocketException or ObjectDisposedException) { }
    }

    private async Task OneAsync(TcpClient client)
    {
        using var _ = client;
        try
        {
            var stream = client.GetStream();
            var got = new MemoryStream();
            var buffer = new byte[16 * 1024];
            int end;
            while ((end = got.GetBuffer().AsSpan(0, (int)got.Length).IndexOf("\r\n\r\n"u8)) < 0)
            {
                var n = await stream.ReadAsync(buffer);
                if (n == 0) return;
                got.Write(buffer, 0, n);
            }
            var lines = Encoding.Latin1.GetString(got.GetBuffer(), 0, end).Split("\r\n");
            var (method, path) = (lines[0].Split(' ')[0], lines[0].Split(' ')[1]);
            string Header(string name) => lines.FirstOrDefault(l => l.StartsWith(name + ":", StringComparison.OrdinalIgnoreCase))?[(name.Length + 1)..].Trim() ?? "";
            if (path.StartsWith(Routes, StringComparison.Ordinal))
            {
                var length = int.TryParse(Header("Content-Length"), out var l) ? l : 0;
                while (got.Length < end + 4 + length) { var n = await stream.ReadAsync(buffer); if (n == 0) return; got.Write(buffer, 0, n); }
                var (status, type, body, tag) = await AnswerAsync(method, path[Routes.Length..].TrimStart('/'), Encoding.UTF8.GetString(got.GetBuffer(), end + 4, length));
                await WriteAsync(stream, status, type, body, tag);
                return;
            }
            // One request for each connection, so that the head of every one is seen; a socket stays open.
            var socket = Header("Upgrade").Length > 0;
            if (!socket) lines = [.. lines.Where(x => !x.StartsWith("Connection:", StringComparison.OrdinalIgnoreCase)), "Connection: close"];
            using var real = new TcpClient();
            await real.ConnectAsync(IPAddress.Loopback, daemon);
            var to = real.GetStream();
            // The daemon checks the address it is called by.
            for (var i = 0; i < lines.Length; i++) lines[i] = lines[i].Replace(Url.Authority, $"127.0.0.1:{daemon}", StringComparison.Ordinal);
            await to.WriteAsync(Encoding.Latin1.GetBytes(string.Join("\r\n", lines) + "\r\n\r\n"));
            await to.WriteAsync(got.GetBuffer().AsMemory(end + 4, (int)got.Length - end - 4));
            var up = stream.CopyToAsync(to);
            if (path.Split('?')[0] == "/api/shell") await ShellAsync(to, stream);
            else await to.CopyToAsync(stream);
        }
        catch (Exception e) when (e is IOException or SocketException or ObjectDisposedException) { }
    }

    /// <summary>The machine says that it can list devices.</summary>
    private static async Task ShellAsync(Stream from, Stream to)
    {
        var all = new MemoryStream();
        await from.CopyToAsync(all);
        var text = Encoding.Latin1.GetString(all.ToArray());
        var cut = text.IndexOf("\r\n\r\n", StringComparison.Ordinal) + 4;
        var (head, body) = (text[..cut], text[cut..]);
        const string mark = "\"capabilities\":[";
        var at = body.IndexOf(mark, StringComparison.Ordinal);
        if (at >= 0)
        {
            const string more = "\"simulators\",";
            body = body.Insert(at + mark.Length, more);
            head = System.Text.RegularExpressions.Regex.Replace(head, @"(?i)(content-length: *)(\d+)", m => m.Groups[1].Value + (int.Parse(m.Groups[2].Value) + more.Length));
        }
        await to.WriteAsync(Encoding.Latin1.GetBytes(head + body));
    }

    private static async Task WriteAsync(Stream to, int status, string type, byte[] body, string tag)
    {
        await to.WriteAsync(Encoding.ASCII.GetBytes($"HTTP/1.1 {status} x\r\nContent-Type: {type}\r\nContent-Length: {body.Length}\r\n{(tag.Length > 0 ? $"ETag: \"{tag}\"\r\n" : "")}Connection: close\r\n\r\n"));
        await to.WriteAsync(body);
        await to.FlushAsync();
    }

    private static object Device(string id, string name, string runtime, bool on) => new { id, name, platform = "android", runtime, state = on ? "Booted" : "Shutdown", is_available = true };
    private object[] All => [Device("pixel", "Pixel 9", "Android 16", on["pixel"]), Device("tablet", "Pixel Tablet", "Android 15", on["tablet"])];

    private async Task<(int Status, string Type, byte[] Body, string Tag)> AnswerAsync(string method, string route, string body)
    {
        (int, string, byte[], string) Json(object value, int status = 200) => (status, "application/json", JsonSerializer.SerializeToUtf8Bytes(value), "");
        var parts = route.Split('?')[0].Split('/');
        if (method == "POST") Asked.Enqueue($"POST {route} {body}");
        switch (parts[0])
        {
            case "": return Json(All);
            case "discovery": return Json(new { devices = All, warning = "adb: server version (41) does not match this client (39)" });
            case "focus": return Json(new { });
            case "hosts": return Json(new { hosts = new[] { new { id = "ssh://ci@lab", kind = "ssh", label = "lab", status = "ready", message = (string?)null, devices = new[] { Device("far", "Galaxy S25", "Android 15", true) } } } });
            case "toolchain" when parts.Length > 1: Tools = true; return Json(new { });
            case "toolchain": return Json(new { input = Tools, agentDevice = new { installed = Tools, version = "0.7.1", reason = Tools ? null : "agent-device is not installed." }, android = new { available = true } });
        }
        if (parts.Length < 2 || !on.ContainsKey(parts[0])) return Json(new { error = "Unknown device" }, 404);
        var id = parts[0];
        switch (parts[1])
        {
            case "boot": await Task.Delay(1200); on[id] = true; return Json(new { });
            case "shutdown": on[id] = false; return Json(new { });
            case "detail": return Json(new { settings = new { appearance = "light", text_size = "default", reduce_motion = false, increase_contrast = false }, foreground_app = "com.example.shop" });
            case "events": return Json(Asked.Select((a, i) => new { id = i + 1, ts_ms = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), summary = a.Split(' ')[1], ok = true }));
            case "action" when Fails is { } why: Fails = null; return Json(new { error = why }, 500);
            case "action" or "input": return Json(new { });
            case "frame" or "screenshot":
                if (route.Contains("since=", StringComparison.Ordinal)) await Task.Delay(400);
                var n = Interlocked.Increment(ref frame);
                return (200, "image/png", Picture(id == "tablet" ? (800, 500) : (360, 780), id, n), "f" + n);
            default: return Json(new { error = "No such route" }, 404);
        }
    }

    private static byte[] Picture((int W, int H) size, string name, int n)
    {
        using var map = new Bitmap(size.W, size.H);
        using (var g = Graphics.FromImage(map))
        {
            g.Clear(Color.FromArgb(24, 60, 92));
            using var big = new Font("Segoe UI", 28);
            using var small = new Font("Segoe UI", 16);
            g.FillRectangle(Brushes.White, 24, 120, size.W - 48, 110);
            g.DrawString("The lamp shop", small, Brushes.Black, 36, 140);
            g.DrawString(name, big, Brushes.White, 24, 40);
            g.DrawString("picture " + n, small, Brushes.LightGray, 24, size.H - 60);
        }
        var to = new MemoryStream();
        map.Save(to, ImageFormat.Png);
        return to.ToArray();
    }

    public void Dispose() => listener.Stop();
}
