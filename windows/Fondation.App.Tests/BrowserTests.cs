using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using Fondation.App.Browser;
using Fondation.App.Devices;
using uniffi.fondation_client_core;
using Xunit;

namespace Fondation.App.Tests;

/// <summary>The browser of the panel, the tabs of the machine's browser, the profiles and their cookies, on fakes.</summary>
public sealed class BrowserTests : IDisposable
{
    private readonly TestApp t = new(online: true);
    private readonly TempFolder temp = new();
    private readonly Page page = new();
    private readonly Store store = new();
    public void Dispose() { t.Dispose(); temp.Dispose(); }

    private sealed class Store : ICaptureStore
    {
        public string? Folder { get; set; }
        public byte[]? Copied { get; private set; }
        public bool CopyPicture(byte[] png) { Copied = png; return true; }
    }

    private sealed class Page : IBrowserPage
    {
        public List<string> Did { get; } = [];
        public bool? Found { get; set; } = true;
        public byte[]? Picture { get; set; } = [1, 2, 3];
        public bool Films { get; set; } = true;
        public void Open(string url) => Did.Add("open " + url);
        public void Reload(bool ignoreCache) => Did.Add("reload " + ignoreCache);
        public void SetZoom(double zoom) => Did.Add(FormattableString.Invariant($"zoom {zoom}"));
        public void SetMuted(bool on) => Did.Add("muted " + on);
        public Task<bool?> FindAsync(string text, bool backwards) { Did.Add($"find {text} {backwards}"); return Task.FromResult(Found); }
        public void EndFind() => Did.Add("end find");
        public Task<byte[]?> CaptureAsync() => Task.FromResult(Picture);
        public Task ClearAsync(bool cookies) { Did.Add("clear " + cookies); return Task.CompletedTask; }
        public Task<bool> StartRecordingAsync(string file, int framesPerSecond) { Did.Add($"film {framesPerSecond}"); return Task.FromResult(Films); }
        public Task<bool> StopRecordingAsync() => Task.FromResult(Films);
        public void TakeKeyboard(bool on) { }
    }

    private BrowserModel Browser()
    {
        var model = new BrowserModel(t.Model, store);
        model.Attach(page);
        return model;
    }

    [Fact]
    public void The_history_follows_the_address_bar_and_the_links_of_the_page()
    {
        var m = Browser();
        Assert.False(m.Navigate("   "));
        Assert.True(m.Navigate("localhost:3000"));
        Assert.Equal("http://localhost:3000", m.Url!.TrimEnd('/'));
        m.Moved("http://localhost:3000/cart", true);
        Assert.True(m.CanGoBack);
        m.Go(-1);
        Assert.Equal("http://localhost:3000", m.Url!.TrimEnd('/'));
        Assert.True(m.CanGoForward);
        // Sent elsewhere by the server: no new step.
        m.Moved("http://localhost:3000/login", false);
        Assert.False(m.CanGoBack);
        Assert.Equal("http://localhost:3000/login", m.Url);
        m.Moved("about:blank", true);
        Assert.Equal("http://localhost:3000/login", m.Url);
    }

    [Fact]
    public void A_page_that_waits_opens_with_its_view_and_a_loaded_one_is_remembered()
    {
        var m = new BrowserModel(t.Model, store);
        m.Navigate("https://example.com/a");
        Assert.Empty(page.Did);
        m.Attach(page);
        Assert.Contains(page.Did, d => d.StartsWith("open https://example.com/a", StringComparison.Ordinal));
        m.Loaded("Example");
        Assert.Equal("Example", m.Title);
        Assert.Equal("Example", Assert.Single(m.Recents).title);
        m.Failed("no route");
        Assert.Equal(("example.com", "no route"), m.Failure);
        m.Reload();
        Assert.Null(m.Failure);
        m.Forget(m.Recents[0].url);
        Assert.Empty(m.Recents);
    }

    [Fact]
    public async Task Find_zoom_and_the_commands()
    {
        var m = Browser();
        var asked = 0;
        m.AddressAsked += () => asked++;
        m.OpenFind();
        Assert.False(m.Finding);
        Assert.NotNull(m.Toast);
        Assert.False(m.Run("preview.refresh"));
        m.Navigate("https://example.com");
        Assert.True(m.Run("preview.refresh"));
        Assert.True(m.Run("preview.focusUrl"));
        Assert.True(m.Run("preview.find"));
        Assert.False(m.Run("preview.unknown"));
        Assert.Equal(1, asked);
        Assert.True(m.Finding);
        page.Found = false;
        m.SetFindText("cart");
        await m.FindAsync(true);
        Assert.True(m.FindMissed);
        Assert.Contains("find cart True", page.Did);
        m.CloseFind();
        Assert.Equal((false, "", false), (m.Finding, m.FindText, m.FindMissed));
        Assert.Null(m.ZoomBadge);
        m.Run("preview.zoomIn");
        Assert.True(m.Zoom > 1);
        Assert.NotNull(m.ZoomBadge);
        m.ResetZoom();
        Assert.Equal(1, m.Zoom);
    }

    [Fact]
    public async Task The_captures_go_to_the_folder_and_say_what_failed()
    {
        var m = Browser();
        await m.ToggleRecordingAsync();
        Assert.False(m.Recording);
        m.Navigate("https://example.com");
        // No folder: only the clipboard.
        await m.ScreenshotAsync();
        Assert.Null(m.Capture);
        Assert.Equal([1, 2, 3], store.Copied);
        store.Folder = Path.GetDirectoryName(temp.File("x"))!;
        Directory.CreateDirectory(store.Folder);
        var saving = m.ScreenshotAsync();
        for (var i = 0; i < 100 && m.Capture is null; i++) await Task.Delay(20);
        Assert.Equal([1, 2, 3], File.ReadAllBytes(m.Capture!));
        m.CopyCapturePath();
        Assert.True(m.CapturePathCopied);
        m.DismissCapture();
        await m.ToggleRecordingAsync();
        Assert.True(m.Recording);
        await m.ToggleRecordingAsync();
        Assert.EndsWith(".mp4", m.Film);
        page.Films = false;
        m.DismissFilm();
        await m.ToggleRecordingAsync();
        Assert.False(m.Recording);
        page.Picture = null;
        await m.ScreenshotAsync();
        Assert.Null(m.Capture);
        _ = saving;
    }

    [Fact]
    public void The_device_toolbar_and_the_drawing()
    {
        var m = Browser();
        m.Navigate("https://example.com");
        m.ShowDeviceBar(true);
        var phone = Rust.BrowserPresets().First(p => p.label.Contains("×", StringComparison.Ordinal));
        m.ChoosePreset(phone.name);
        var v = m.Fit(900, 900);
        var upright = (v.size.width, v.size.height);
        Assert.Contains($"{v.size.width}×{v.size.height}", phone.label);
        m.Change(900, 900, new BrowserDeviceChange.Rotate());
        v = m.Fit(900, 900);
        Assert.Equal(upright, (v.size.height, v.size.width));
        m.Annotate(true);
        m.Draw(1, 1, true);
        m.Draw(9, 9, false);
        Assert.True(m.Drawing.canUndo);
        m.Annotate(false);
        Assert.False(m.Drawing.canClear);
    }

    [Fact]
    public async Task Cookies_and_the_cache_are_cleared_then_the_page_comes_again_and_a_tab_is_muted()
    {
        var m = Browser();
        m.Navigate("https://example.com");
        await m.ClearAsync(true);
        Assert.Equal(["clear True", "reload False"], page.Did.TakeLast(2));
        Assert.Equal("Cookies cleared", m.Toast);
        await m.ClearAsync(false);
        Assert.Contains("clear False", page.Did);
        Assert.Equal("Cache cleared", m.Toast);
        m.Muted = true;
        Assert.Equal("muted True", page.Did[^1]);
    }

    // The machine's browser

    private const string Tabs = """[{"tab_id":"a","url":"http://localhost:3000/","title":"Shop","headless":true,"thread_id":"t1"}]""";

    [Fact]
    public async Task A_page_that_an_agent_opens_shows_in_the_panel_and_closes()
    {
        t.Give(TestApp.T("t1"));
        t.Model.Shell.Open("t1");
        var m = new ServerBrowserModel(t.Model);
        m.TakeTabs("[]", true);
        Assert.Null(m.Shown);
        m.TakeTabs(Tabs, false);
        Assert.Equal("a", m.Shown?.id);
        Assert.Equal("browser", t.Model.Shell.Panel.Shown);
        Assert.Equal("t1", m.Options(m.Shown!).threadId);
        t.Core.Routes["DELETE /api/preview/a"] = _ => new(200, "{}");
        t.Core.Routes["GET /api/preview"] = _ => new(200, "[]");
        await m.CloseAgentAsync();
        Assert.Null(m.Shown);
    }

    [Fact]
    public async Task A_page_that_waits_for_a_person_is_told_once_and_a_refused_control_says_so()
    {
        t.Give(TestApp.T("t1"));
        var told = new List<Action>();
        var m = new ServerBrowserModel(t.Model, (_, _, _, open) => told.Add(open));
        const string none = "[]", one = """[{"request_id":"i1","thread_id":"t1","tab_id":"a","reasons":["captcha"]}]""";
        m.TakeInterventions(none, true);
        m.TakeInterventions(one, false);
        m.TakeInterventions(one, false);
        Assert.Single(told)();
        Assert.Equal(("a", "t1"), (m.Requested, t.Model.Shell.ThreadId));
        t.Core.Routes["POST /api/preview/a/control"] = _ => new(409, "busy");
        await m.ControlAsync("a", true);
        Assert.Contains(t.Model.Toasts.Toasts, x => x.Title == Texts.Browser_TakeFailed);
    }

    [Fact]
    public async Task A_port_is_relayed_on_the_loopback_only()
    {
        var forwards = new PortForwards();
        // Nothing listens there.
        using var probe = new TcpListener(IPAddress.Loopback, 0);
        probe.Start();
        var free = ((IPEndPoint)probe.LocalEndpoint).Port;
        probe.Stop();
        Assert.Equal(PortForwards.Unavailable(free), await forwards.StartAsync(free, "127.0.0.2"));
        Assert.False(forwards.Is(free));
        // The "machine" is another address of the loopback network.
        using var far = new TcpListener(IPAddress.Parse("127.0.0.2"), free);
        far.Start();
        _ = Task.Run(async () =>
        {
            while (true)
            {
                using var c = await far.AcceptTcpClientAsync();
                var buffer = new byte[5];
                if (await c.GetStream().ReadAtLeastAsync(buffer, 5, false) == 5) await c.GetStream().WriteAsync("hello"u8.ToArray());
            }
        });
        Assert.Null(await forwards.StartAsync(free, "127.0.0.2"));
        Assert.True(forwards.Is(free));
        using (var client = new TcpClient())
        {
            await client.ConnectAsync(IPAddress.Loopback, free);
            await client.GetStream().WriteAsync("12345"u8.ToArray());
            var answer = new byte[5];
            await client.GetStream().ReadExactlyAsync(answer);
            Assert.Equal("hello", Encoding.ASCII.GetString(answer));
        }
        forwards.Stop(free);
        Assert.False(forwards.Is(free));
    }

    // The profiles and the cookies

    private static BrowserCookie Cookie(string name, string value) => new("example.com", name, value, "/", null, false, false);

    [Fact]
    public async Task Profiles_are_added_renamed_and_removed()
    {
        var p = new BrowserProfiles(t.Model, temp.File("browser"));
        var first = p.Default;
        Assert.False(p.Add(first));
        Assert.True(p.Add("Work: a/b"));
        Assert.Equal(Path.GetFullPath(temp.File("browser")), Path.GetDirectoryName(Path.GetFullPath(p.Folder("Work: a/b"))));
        p.SetDefault("Work: a/b");
        Assert.Equal(1u, p.Keep("Work: a/b", [Cookie("s", "secret-value")]));
        Assert.DoesNotContain("secret-value", Encoding.UTF8.GetString(File.ReadAllBytes(Path.Combine(p.Folder("Work: a/b"), "imported.bin"))));
        Assert.True(p.Rename("Work: a/b", "Work"));
        Assert.False(p.Rename("Work", first));
        Assert.Equal("Work", p.Default);
        Assert.Equal("secret-value", Assert.Single(p.WaitingFor("Work")).value);
        p.Taken("Work");
        Assert.Empty(p.WaitingFor("Work"));
        await p.RemoveAsync("Work");
        Assert.Equal([first], p.All);
        Assert.Equal(first, p.Default);
        // The last one stays.
        await p.RemoveAsync(first);
        Assert.Single(p.All);
    }

    private static BrowserCookieRow Row(string mark, string value, byte[] key, int skip = 0)
    {
        var plain = new byte[skip].Concat(Encoding.UTF8.GetBytes(value)).ToArray();
        var (nonce, sealedText, tag) = (new byte[12], new byte[plain.Length], new byte[16]);
        using (var aes = new AesGcm(key, 16)) aes.Encrypt(nonce, plain, sealedText, tag);
        return new(Cookie("c", ""), [.. Encoding.ASCII.GetBytes(mark), .. nonce, .. sealedText, .. tag], (uint)skip);
    }

    [Fact]
    public void Cookies_open_with_the_key_of_their_browser_and_closed_ones_are_said()
    {
        var key = RandomNumberGenerator.GetBytes(32);
        var read = CookieReader.Decrypt([Row("v10", "one", key), Row("v11", "two", key, 32), Row("v20", "three", key), Row("v10", "other", RandomNumberGenerator.GetBytes(32))], key, "Chrome");
        Assert.Equal(["one", "two"], read.Select(c => c.value));
        var closed = Assert.Throws<CookieReadException>(() => CookieReader.Decrypt([Row("v20", "three", key)], key, "Chrome"));
        Assert.Contains("Chrome", closed.Message);
    }

    [Fact]
    public async Task An_import_waits_for_the_browser_to_quit_and_says_what_failed()
    {
        var p = new BrowserProfiles(t.Model, temp.File("browser"));
        var folder = temp.File("firefox");
        Directory.CreateDirectory(folder);
        var source = new CookieSource("firefox", "Firefox", "firefox", folder, true);
        var running = true;
        var m = new CookieImport(t.Model, p, source) { IsRunning = () => running };
        await m.StartAsync();
        Assert.Equal(CookieImport.Step.Quit, m.At);
        running = false;
        await m.StartAsync();
        Assert.Equal((CookieImport.Step.Done, Texts.Cookies_None), (m.At, m.Message));
        Directory.CreateDirectory(Path.Combine(folder, "a.default"));
        File.WriteAllText(Path.Combine(folder, "a.default", "cookies.sqlite"), "not a database");
        await m.StartAsync();
        Assert.Equal(CookieImport.Step.Failed, m.At);
        Assert.Single(p.All);
    }

    // The devices

    [Fact]
    public void A_machine_without_device_routes_says_so()
    {
        var devices = new DevicesModel(t.Model);
        t.Give();
        Assert.True(devices.Available);
        t.Core.Give(new Core.ShellInfo("Desk", [], [], 0) { Machine = new Core.MachineInfo("m", "Desk", "1", 1, 1) { Capabilities = ["terminal"] } });
        Assert.False(devices.Available);
        t.Core.Give(t.Core.Shell! with { Machine = t.Core.Shell!.Machine! with { Capabilities = ["terminal", DevicesModel.Feature] } });
        Assert.True(devices.Available);
    }
}
