using System.Net;
using System.Net.Sockets;
using System.Text;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;
using Xunit.Abstractions;
using static Fondation.App.UiTests.Steps;

namespace Fondation.App.UiTests;

/// <summary>The browser of the panel on pages that this test serves, its settings, and a tab of the machine's browser on a real fondationd.</summary>
public sealed class BrowserUiTest(ITestOutputHelper output)
{
    private static readonly string Folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "web-shop");
    private static readonly string Captures = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "captures");

    private void Guard(AppDriver app, Action run) => Steps.Guard(output, app, run);

    /// <summary>A small shop on this PC. It ends with the test.</summary>
    private sealed class Shop : IDisposable
    {
        private readonly TcpListener listener = new(IPAddress.Loopback, 0);
        public int Port { get; }
        public string Url => $"http://localhost:{Port}/";

        /// <summary>The cookies of the last request.</summary>
        public string Cookies { get; private set; } = "";

        /// <summary>How often its first page was asked for.</summary>
        public int Visits { get; private set; }

        public Shop()
        {
            listener.Start();
            Port = ((IPEndPoint)listener.LocalEndpoint).Port;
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
                using var reader = new StreamReader(client.GetStream(), Encoding.ASCII, false, 4096, true);
                if (await reader.ReadLineAsync() is not { } first) return;
                var path = first.Split(' ')[1];
                while (await reader.ReadLineAsync() is { Length: > 0 } line) if (line.StartsWith("Cookie:", StringComparison.OrdinalIgnoreCase) && path == "/") Cookies = line;
                if (path == "/") Visits++;
                var body = path switch
                {
                    "/cart" => "<title>Your cart</title><h1>Your cart</h1><p>Two lamps.</p><a href='/'>Back to the shop</a>",
                    "/ask" => "<title>Ask</title><h1>Ask</h1><button style='position:fixed;inset:80px 0 0 0;width:100%;font-size:40px' onclick=\"document.title='Said '+confirm('Empty the cart?')\">Empty</button>",
                    _ => "<title>The lamp shop</title><style>body{font:16px sans-serif;background:#fff;color:#111}@media(prefers-color-scheme:dark){body{background:#123;color:#eee}}</style><h1>The lamp shop</h1><p>Every lamp has a shade. This lamp is new.</p><a id=cart href='/cart' style='display:block;font-size:30px'>Open the cart</a><input id=q placeholder='Search' autofocus>",
                };
                var bytes = Encoding.UTF8.GetBytes("<!doctype html><meta charset=utf-8>" + body);
                var stream = client.GetStream();
                await stream.WriteAsync(Encoding.ASCII.GetBytes($"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {bytes.Length}\r\nConnection: close\r\n\r\n"));
                await stream.WriteAsync(bytes);
            }
            catch (IOException) { }
        }

        public void Dispose() => listener.Stop();
    }

    private static async Task<AppDriver> StartAsync()
    {
        Environment.SetEnvironmentVariable("FONDATION_ENABLE_REPLAY", "1");
        Environment.SetEnvironmentVariable("FONDATION_CAPTURE_DIR", Captures);
        AppDriver.Patience = 20;
        AppDriver.StartFresh();
        Directory.CreateDirectory(Folder);
        if (Directory.Exists(Captures)) Directory.Delete(Captures, true);
        Directory.CreateDirectory(Captures);
        var app = Open();
        AppDriver.Until("the daemon the app starts", () => File.Exists(Path.Combine(AppDriver.Home, "data", "daemon.json")), 90);
        app.Text("No projects yet");
        await AppDriver.Dispatch(new { type = "create_project", project_id = "prj_shop", name = "web-shop", root_path = Folder });
        await AppDriver.CreateThread("thr_main", "prj_shop", "Read the cart", "replay");
        AppDriver.Until("the thread", () => app.Shows("thr_main"), 30);
        app.Click("thr_main");
        return app;
    }

    private static void Show(AppDriver app)
    {
        app.Click("fd.panel.newTab");
        app.Click("fd.panel.launcher.browser");
        app.Find("fd.browser");
    }

    private static void Type(AppDriver app, string address)
    {
        var box = app.Find("fd.browser.address").AsTextBox();
        box.Focus();
        box.Text = address;
        Keyboard.Type(VirtualKeyShort.ENTER);
    }

    /// <summary>The page calls itself this, as its tab says.</summary>
    private static void Titled(AppDriver app, string title) => AppDriver.Until($"the page \"{title}\"", () => app.Window.FindFirstDescendant("fd.panel.tab.browser")?.Name == title, 40);

    private static void Preview(AppDriver app, string item) { app.Click("fd.browser.menu"); Menu(app, item); }

    [UiFact]
    public async Task A_page_its_tools_and_its_captures()
    {
        using var shop = new Shop();
        using var app = await StartAsync();
        Guard(app, () =>
        {
            Show(app);
            app.Text("No preview yet");
            Both(app, "browser-empty");
            Type(app, $"localhost:{shop.Port}");
            Titled(app, "The lamp shop");
            Both(app, "browser-page");

            // Find, by the keyboard.
            app.Find("fd.browser.address").Focus();
            AppDriver.Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.KEY_F);
            app.Find("fd.browser.find").AsTextBox().Text = "lamp";
            app.Find("fd.browser.find").Focus();
            Keyboard.Type(VirtualKeyShort.ENTER);
            Thread.Sleep(700);
            Assert.False(app.Shows("fd.browser.notFound"));
            AppDriver.Shot("browser-find", app.Window);
            app.Find("fd.browser.find").AsTextBox().Text = "sofa";
            app.Click("fd.browser.findNext");
            app.Find("fd.browser.notFound");
            AppDriver.Shot("browser-not-found", app.Window);
            app.Click("fd.browser.findClose");

            // The zoom, and its badge.
            app.Find("fd.browser.address").Focus();
            AppDriver.Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.OEM_PLUS);
            app.Find("fd.browser.zoom");
            app.Click("fd.browser.menu");
            Named(app, "Annotate elements, regions, and drawings");
            AppDriver.ShotHere("browser-menu", app.Window);
            Keyboard.Type(VirtualKeyShort.ESCAPE);
            Thread.Sleep(300);
            app.Click("fd.browser.zoom");
            AppDriver.Until("no badge", () => !app.Shows("fd.browser.zoom"), 10);

            // A real click on the link, then back.
            var page = app.Find("fd.browser.page");
            var link = AppDriver.Until("the link", () => page.FindFirstDescendant(c => c.ByName("Open the cart")), 20);
            Mouse.Click(link.GetClickablePoint());
            Titled(app, "Your cart");
            app.Click("fd.browser.back");
            Titled(app, "The lamp shop");
            app.Click("fd.browser.forward");
            Titled(app, "Your cart");
            app.Click("fd.browser.back");
            Titled(app, "The lamp shop");

            // The device toolbar.
            Preview(app, "Show device toolbar");
            app.Click("fd.browser.preset");
            Thread.Sleep(400);
            AppDriver.ShotHere("browser-presets", app.Window);
            app.Window.FindAllDescendants().First(e => e.Properties.Name.ValueOrDefault?.StartsWith("iPhone", StringComparison.Ordinal) == true).AsMenuItem().Invoke();
            Thread.Sleep(500);
            var wide = app.Find("fd.browser.width").AsTextBox().Text;
            Both(app, "browser-device");
            app.Click("fd.browser.rotate");
            AppDriver.Until("it turned", () => app.Find("fd.browser.height").AsTextBox().Text == wide, 10);
            app.Click("fd.browser.deviceClose");

            // The drawing goes in the picture.
            Preview(app, "Annotate elements, regions, and drawings");
            var r = app.Find("fd.browser.page").BoundingRectangle;
            AppDriver.DragTo(new(r.Left + 60, r.Top + 260), new(r.Left + 260, r.Top + 340));
            AppDriver.Shot("browser-drawing", app.Window);
            app.Click("fd.browser.copyDrawing");
            app.Find("fd.browser.card");
            AppDriver.Shot("browser-shot-saved", app.Window);
            Assert.True(new FileInfo(Assert.Single(Directory.GetFiles(Captures, "*.png"))).Length > 1000);
            app.Click("fd.browser.card.attach");
            app.Click("fd.browser.drawn");

            // The film.
            Preview(app, "Start recording");
            Thread.Sleep(3000);
            Preview(app, "Stop recording");
            AppDriver.Until("the film", () => app.Shows("fd.browser.card") || app.Shows("fd.browser.toast"), 20);
            AppDriver.Shot("browser-film", app.Window);
            Assert.True(new FileInfo(Assert.Single(Directory.GetFiles(Captures, "*.mp4"))).Length > 1000);

            // The page that does not answer, then what was used lately.
            Type(app, "localhost:9");
            app.Find("fd.browser.failure.reload");
            Both(app, "browser-failure");
        });
    }

    [UiFact]
    public async Task The_floating_window_and_the_keyboard()
    {
        using var shop = new Shop();
        using var app = await StartAsync();
        Guard(app, () =>
        {
            Show(app);
            Type(app, shop.Url);
            Titled(app, "The lamp shop");
            // Another tab and back: the page opens again.
            app.Click("fd.panel.tab.diff");
            Thread.Sleep(500);
            app.Click("fd.panel.tab.browser");
            app.Find("fd.browser.page");
            AppDriver.Until("the page again", () => shop.Visits > 1, 20);
            Thread.Sleep(1500);
            AppDriver.Shot("browser-again", app.Window);
            app.Click("fd.browser.take");
            AppDriver.Until("the page has the keyboard", () => app.Find("fd.browser.take").Name == "Release control", 10);
            Keyboard.Type("shade");
            AppDriver.Shot("browser-keyboard", app.Window);
            AppDriver.Keys(VirtualKeyShort.SHIFT, VirtualKeyShort.ESCAPE);
            AppDriver.Until("the app has the keyboard", () => app.Find("fd.browser.take").Name == "Take control", 10);
            app.Click("fd.browser.float");
            var small = AppDriver.Until("the floating window", () => app.Windows.FirstOrDefault(w => w.FindFirstDescendant("fd.floating.close") is not null), 20);
            Thread.Sleep(2500);
            AppDriver.ShotHere("browser-floating", app.Window);
            small.FindFirstDescendant("fd.floating.pop")!.AsButton().Invoke();
            Thread.Sleep(800);
            AppDriver.ShotHere("browser-popped", app.Window);
            small.FindFirstDescendant("fd.floating.panel")!.AsButton().Invoke();
            AppDriver.Until("the floating window closed", () => app.Windows.All(w => w.FindFirstDescendant("fd.floating.close") is null), 20);
            app.Find("fd.browser");
        });
    }

    [UiFact]
    public async Task The_settings_and_the_cookies_of_another_browser()
    {
        var firefox = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Mozilla", "Firefox", "Profiles", "a.default");
        Directory.CreateDirectory(firefox);
        Seed.Database(Path.Combine(firefox, "cookies.sqlite"), "CREATE TABLE IF NOT EXISTS moz_cookies (host TEXT, name TEXT, value TEXT, path TEXT, expiry INTEGER, isSecure INTEGER, isHttpOnly INTEGER)", "DELETE FROM moz_cookies",
            $"INSERT INTO moz_cookies VALUES ('localhost', 'basket', 'two-lamps', '/', {DateTimeOffset.UtcNow.AddDays(9).ToUnixTimeSeconds()}, 0, 0)");
        using var shop = new Shop();
        using var app = await StartAsync();
        Guard(app, () =>
        {
            app.SetAdvanced(true);
            void Go() { app.OpenSettings("browser-and-devices"); app.Find("fd.settings.browser.add"); }
            Go();
            Both(app, "browser-settings", Go);
            app.Click("fd.settings.browser.add");
            Thread.Sleep(400);
            AppDriver.ShotHere("browser-settings-add", app.Window);
            Menu(app, "Firefox");
            app.Find("fd.cookies.import");
            AppDriver.Shot("cookies-choose", app.Window);
            app.Click("fd.cookies.import");
            app.Find("fd.cookies.done");
            Assert.Equal("Imported 1 cookie", app.Find("fd.cookies.said").Name);
            AppDriver.Shot("cookies-done", app.Window);
            app.Click("fd.cookies.done");
            app.Click("fd.settings.browser.profile.Firefox cookies");
            Menu(app, "Set as default");
            app.Click("fd.settings.browser.profile.Firefox cookies");
            Menu(app, "Rename Firefox cookies");
            app.Find("fd.settings.browser.name").AsTextBox().Text = "Shop";
            app.Click("fd.settings.browser.name.ok");
            app.Find("fd.settings.browser.profile.Shop");
            AppDriver.Until("the fold", () => app.Window.FindAllDescendants(c => c.ByName("Advanced")).FirstOrDefault(e => e.Properties.ItemStatus.ValueOrDefault == "Collapsed"), 10).AsButton().Invoke();
            app.Reach("fd.settings.browser.viewport");
            AppDriver.Shot("browser-settings-profiles", app.Window);
            app.CloseSettings();
            // The browser of the panel opens in this profile, with its cookie.
            Show(app);
            Type(app, shop.Url);
            Titled(app, "The lamp shop");
            Assert.Contains("basket=two-lamps", shop.Cookies);
            app.OpenSettings("browser-and-devices");
            app.Click("fd.settings.browser.profile.Shop");
            Menu(app, "Remove profile and data");
            Named(app, "Remove Shop?");
            AppDriver.ShotHere("browser-settings-remove", app.Window);
            Press(app, "PrimaryButton");
            AppDriver.Until("it went", () => !app.Shows("fd.settings.browser.profile.Shop"), 10);
        });
    }

    [UiFact]
    public async Task A_page_that_an_agent_opened()
    {
        using var shop = new Shop();
        using var app = await StartAsync();
        await Task.Delay(2500);
        // The browser of the machine is Edge here: an agent opens a page in it with this tool.
        var opened = (await AppDriver.Api(HttpMethod.Post, "/mcp", new { jsonrpc = "2.0", id = 1, method = "tools/call", @params = new { name = "preview_open", arguments = new { thread_id = "thr_main", url = shop.Url + "ask" } } })).GetRawText();
        output.WriteLine(opened[..Math.Min(400, opened.Length)]);
        Guard(app, () =>
        {
            app.Find("fd.server");
            app.Find("fd.server.agent");
            AppDriver.Until("the page, or why there is none", () => app.Shows("fd.server.take") || app.Shows("fd.server.failure"), 60);
            Thread.Sleep(3000);
            Both(app, "server-page");
            Assert.False(app.Shows("fd.server.failure"), "the machine's browser did not start");
            AppDriver.Until("control can be taken", () => app.Find("fd.server.take").IsEnabled, 30);
            app.Click("fd.server.take");
            app.Find("fd.server.release");
            // A real click on the button of the page: the page asks.
            var r = app.Find("fd.server").BoundingRectangle;
            Mouse.Click(new System.Drawing.Point(r.Left + r.Width / 2, r.Top + r.Height * 2 / 3));
            app.Find("fd.server.dialog");
            AppDriver.Shot("server-dialog", app.Window);
            app.Click("fd.server.dialog.accept");
            // The daemon asks the page what was clicked before it reads the answer, and the page waits for the answer: it gives up after 30 s.
            AppDriver.Until("the dialog went", () => !app.Shows("fd.server.dialog"), 45);
            app.Click("fd.server.release");
            app.Find("fd.server.take");
            app.Click("fd.browser.closeAgents");
            Named(app, "Close browser while the agent is using it?");
            Thread.Sleep(600);
            AppDriver.ShotHere("server-close", app.Window);
            Press(app, "PrimaryButton");
            app.Find("fd.browser");
        });
    }

    [UiFact]
    public async Task A_website_that_waits_for_a_person()
    {
        using var shop = new Shop();
        var app = await StartAsync();
        EndDaemon(app);
        var at = DateTimeOffset.UtcNow.AddMinutes(-3).ToUnixTimeMilliseconds();
        using (var seed = new Seed(AppDriver.Data))
        {
            seed.Add("thr_main", "r1", at, new { type = "user_message", text = "Order two lamps.", attachments = Array.Empty<object>(), is_steer = false });
            seed.Add("thr_main", "r1", at + 1000, new { type = "browser_intervention", request_id = "int_1", tab_id = "tab_old", url = shop.Url, title = "The lamp shop", reasons = new[] { "password" }, status = "resolved" });
            seed.Add("thr_main", "r1", at + 2000, new { type = "browser_intervention", request_id = "int_2", tab_id = "tab_agent", url = shop.Url + "ask", title = "Ask", reasons = new[] { "captcha", "two_factor" }, status = "pending" });
        }
        app = Open();
        try
        {
            AppDriver.Until("the daemon again", () => File.Exists(Path.Combine(AppDriver.Data, "daemon.json")), 60);
            AppDriver.Until("the thread", () => app.Shows("thr_main"), 60);
            await AppDriver.Api(HttpMethod.Post, "/api/preview", new { tab_id = "tab_agent", url = shop.Url + "ask", title = "Ask", width = 1280, height = 800, appearance = "light", headless = true, thread_id = "thr_main" });
            Guard(app, () =>
            {
                app.Click("thr_main");
                Named(app, "This website needs you");
                Named(app, "Done, thank you");
                app.Find("fd.browser.intervention.take");
                Both(app, "browser-intervention");
                app.Click("fd.browser.intervention.take");
                app.Find("fd.server");
                AppDriver.Shot("browser-intervention-taken", app.Window);
            });
        }
        finally { app.Dispose(); }
    }
}
