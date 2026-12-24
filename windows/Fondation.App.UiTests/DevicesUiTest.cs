using System.Text.Json;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;
using Xunit.Abstractions;
using static Fondation.App.UiTests.Steps;

namespace Fondation.App.UiTests;

/// <summary>
/// The devices: what this PC says without them, then the panel and the settings on a real fondationd whose device routes
/// are played by <see cref="FakeDevices"/>.
/// </summary>
public sealed class DevicesUiTest(ITestOutputHelper output)
{
    private static readonly string Folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "web-shop");
    private static readonly string Captures = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "captures");

    private void Guard(AppDriver app, Action run) => Steps.Guard(output, app, run);

    private static async Task<AppDriver> StartAsync()
    {
        Environment.SetEnvironmentVariable("FONDATION_ENABLE_REPLAY", "1");
        Environment.SetEnvironmentVariable("FONDATION_CAPTURE_DIR", Captures);
        Environment.SetEnvironmentVariable("FONDATION_DAEMON_URL", null);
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
        return app;
    }

    /// <summary>The settings of the browser and the devices, at the devices.</summary>
    private static void Settings(AppDriver app) { app.OpenSettings("browser-and-devices"); app.Reach("fd.settings.devices.check"); app.ScrollTo("fd.settings.page", 75); }

    [UiFact]
    public async Task This_PC_says_that_it_has_no_devices()
    {
        using var app = await StartAsync();
        Guard(app, () =>
        {
            app.SetAdvanced(true);
            Settings(app);
            app.Reach("fd.settings.devices.unavailable");
            AppDriver.Shot("devices-settings-off", app.Window);
            app.CloseSettings();
            app.Click("thr_main");
            app.Click("fd.panel.newTab");
            app.Find("fd.panel.launcher");
            AppDriver.Shot("devices-launcher-off", app.Window);
        });
    }

    [UiFact]
    public async Task The_list_an_open_device_and_the_settings()
    {
        // The daemon first, by itself; then the app through the devices that are played.
        var first = await StartAsync();
        first.SetAdvanced(true);
        first.CloseSettings();
        using var sidecar = JsonDocument.Parse(await File.ReadAllTextAsync(Path.Combine(AppDriver.Data, "daemon.json")));
        using var fake = new FakeDevices(sidecar.RootElement.GetProperty("port").GetInt32());
        Environment.SetEnvironmentVariable("FONDATION_DAEMON_URL", fake.Url.ToString());
        Environment.SetEnvironmentVariable("FONDATION_DAEMON_TOKEN_FILE", Path.Combine(AppDriver.Data, "api-token"));
        AppDriver? app = null;
        try
        {
            // Killed, not quit: its daemon stays.
            first.Dispose();
            app = Open();
            var at = app;
            Guard(at, () =>
            {
                AppDriver.Until("the thread", () => at.Shows("thr_main"), 60);
                at.Click("thr_main");
                at.Click("fd.panel.newTab");
                at.Click("fd.panel.launcher.mdevice");
                at.Find("fd.device");
                // The assistant, the first time.
                if (AppDriver.Until("the panel", () => at.Window.FindFirstDescendant("fd.device.setup.continue") ?? at.Window.FindFirstDescendant("fd.panel.device.start"), 30).AutomationId == "fd.device.setup.continue")
                {
                    Both(at, "device-setup");
                    for (var i = 0; i < 2; i++)
                    {
                        if (at.Shows("fd.device.setup.check")) { at.Click("fd.device.setup.check"); AppDriver.Until("the check", () => at.Find("fd.device.setup.continue").IsEnabled, 20); }
                        at.Click("fd.device.setup.continue");
                        Thread.Sleep(400);
                    }
                    AppDriver.Shot("device-setup-agents", at.Window);
                    at.Click("fd.device.setup.done");
                }
                at.Find("fd.panel.device.start");
                at.Find("fd.device.wall");
                Thread.Sleep(1500);
                Both(at, "device-list");

                at.Click("fd.panel.device.start");
                AppDriver.Until("it starts, then opens", () => at.Shows("fd.device.open"), 30);
                at.Find("fd.device.jump.all");
                AppDriver.Until("its picture", () => at.Shows("fd.device.type"), 20);
                AppDriver.Shot("device-tablet", at.Window);
                Named(at, "Jump to Pixel 9").AsButton().Invoke();
                AppDriver.Until("the other", () => at.Find("fd.device.open").Name == "Pixel 9", 15);
                AppDriver.Until("its picture", () => at.Shows("fd.device.type"), 20);
                Both(at, "device-open");

                // A touch, a swipe, a text.
                var r = at.Find("fd.device.screen").BoundingRectangle;
                var middle = new System.Drawing.Point(r.Left + r.Width / 2, r.Top + r.Height / 2);
                Mouse.Click(middle);
                AppDriver.Until("the tap", () => fake.Asked.Any(a => a.Contains("pixel/input", StringComparison.Ordinal) && a.Contains("tap", StringComparison.Ordinal)), 10);
                AppDriver.DragTo(middle, new(middle.X, middle.Y - 80));
                AppDriver.Until("the swipe", () => fake.Asked.Any(a => a.Contains("swipe", StringComparison.Ordinal)), 10);
                at.Find("fd.device.type").AsTextBox().Text = "lamp";
                at.Find("fd.device.type").Focus();
                Keyboard.Type(VirtualKeyShort.ENTER);
                AppDriver.Until("the text", () => fake.Asked.Any(a => a.Contains("lamp", StringComparison.Ordinal)), 10);
                at.Click("fd.panel.device.home");
                AppDriver.Until("the key", () => fake.Asked.Any(a => a.Contains("home", StringComparison.Ordinal)), 10);

                at.Click("fd.panel.device.tools");
                at.Find("fd.device.tools");
                at.Click("fd.device.tools.relaunch");
                AppDriver.Until("the launch", () => fake.Asked.Any(a => a.Contains("launchApp", StringComparison.Ordinal)), 10);
                at.Click("fd.device.tools.log");
                Both(at, "device-tools");
                fake.Fails = "adb: device offline";
                at.Click("fd.device.tools.terminate");
                at.Find("fd.panel.device.actionError");
                AppDriver.Shot("device-error", at.Window);
                at.Click("fd.device.tools.close");
                at.Click("fd.panel.device.screenshot");
                AppDriver.Until("the file", () => Directory.GetFiles(Captures, "Pixel-9-*.png").Length == 1, 15);

                at.Click("fd.panel.device.more");
                Thread.Sleep(400);
                AppDriver.ShotHere("device-more", at.Window);
                Menu(at, "Float device over chat");
                at.Find("fd.device.floating.close");
                Thread.Sleep(1500);
                Both(at, "device-floating");
                at.Click("fd.device.floating.close");
                AppDriver.Until("the small one closed", () => !at.Shows("fd.device.floating.close"), 10);

                void Go() => Settings(at);
                Both(at, "devices-settings", Go);
                at.OpenSettings("browser-and-devices");
                at.Reach("fd.settings.devices.add").AsButton().Invoke();
                at.Find("fd.settings.devices.source").AsTextBox().Text = "ssh://ci@lab";
                at.Click("fd.settings.devices.source.ok");
                Named(at, "Remove ssh://ci@lab").AsButton().Invoke();
                AppDriver.Until("it went", () => at.Window.FindFirstDescendant(c => c.ByName("Remove ssh://ci@lab")) is null, 10);
            });
        }
        finally
        {
            app?.Dispose();
            Environment.SetEnvironmentVariable("FONDATION_DAEMON_URL", null);
            Environment.SetEnvironmentVariable("FONDATION_DAEMON_TOKEN_FILE", null);
        }
    }
}
