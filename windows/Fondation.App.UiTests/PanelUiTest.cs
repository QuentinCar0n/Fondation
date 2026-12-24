using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Text.Json;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;
using Xunit.Abstractions;

namespace Fondation.App.UiTests;

/// <summary>
/// The right panel on a real fondationd: its tabs and the list of surfaces, the files, a terminal with a real shell, a side
/// chat, the card "Thread details". Pictures in light and dark.
/// </summary>
public sealed class PanelUiTest(ITestOutputHelper output)
{
    private const string Main = "thr_main", Child = "thr_child";
    private static readonly string Folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "web-shop");
    private const VirtualKeyShort Alt = VirtualKeyShort.ALT, Ctrl = VirtualKeyShort.CONTROL, Shift = VirtualKeyShort.SHIFT;

    private void Note(string text) => output.WriteLine($"{DateTime.Now:HH:mm:ss} {text}");

    private static Task Send(string thread, string text) => AppDriver.SendTurn(thread, text);

    private static void Git(string arguments)
    {
        using var p = Process.Start(new ProcessStartInfo("git", "-c user.name=Test -c user.email=test@example.com " + arguments) { WorkingDirectory = Folder, CreateNoWindow = true })!;
        p.WaitForExit(20_000);
    }

    private static void Files()
    {
        Directory.CreateDirectory(Path.Combine(Folder, "src", "cart"));
        Directory.CreateDirectory(Path.Combine(Folder, ".config"));
        Directory.CreateDirectory(Path.Combine(Folder, "empty"));
        File.WriteAllText(Path.Combine(Folder, "README.md"), "# Web shop\n\nA **small** shop.\n\n- Cart\n- Checkout\n\n```ts\nconst total = 3;\n```\n");
        File.WriteAllText(Path.Combine(Folder, "prices.csv"), "Item,Price,Stock\nApple,1.20,40\nBread,2.50,12\nCheese,7.90,3\n");
        File.WriteAllText(Path.Combine(Folder, "page.html"), "<!doctype html><body style='font-family:sans-serif'><h1>Shop</h1><p>Hello from the page.</p></body>");
        File.WriteAllText(Path.Combine(Folder, "src", "cart", "total.ts"), string.Join('\n', Enumerable.Range(1, 1_200).Select(i => i % 100 == 0 ? $"export const needle{i} = total({i});" : $"const line{i} = {i};")));
        File.WriteAllBytes(Path.Combine(Folder, "data.bin"), [.. Enumerable.Range(0, 600).Select(i => (byte)(i % 256))]);
        using (var picture = new Bitmap(320, 200, PixelFormat.Format32bppArgb))
        {
            using var g = Graphics.FromImage(picture);
            g.Clear(Color.Transparent);
            g.FillEllipse(Brushes.CornflowerBlue, 40, 20, 240, 160);
            picture.Save(Path.Combine(Folder, "logo.png"), ImageFormat.Png);
        }
        Git("init -b main");
        Git("add .");
        Git("commit -m first");
        Git("branch other");
        File.AppendAllText(Path.Combine(Folder, "README.md"), "\nMore.\n");
    }

    private void Guard(AppDriver app, Action run)
    {
        try { run(); }
        catch
        {
            AppDriver.Shot("failure", app.Window);
            foreach (var e in app.Window.FindAllDescendants())
            {
                try { if (e.Properties.AutomationId.ValueOrDefault is { Length: > 0 } id) output.WriteLine($"  {id} | {e.Properties.Name.ValueOrDefault?.ReplaceLineEndings(" ")} | {e.Properties.ItemStatus.ValueOrDefault} | off={e.Properties.IsOffscreen.ValueOrDefault}"); }
                catch (System.Runtime.InteropServices.COMException) { }
            }
            var log = Path.Combine(AppDriver.Home, "app", "app.log");
            if (File.Exists(log)) File.Copy(log, Path.Combine(Environment.GetEnvironmentVariable("FONDATION_UI_SHOTS") ?? Path.GetTempPath(), "app.log.png"), true);
            throw;
        }
    }

    private static void Both(AppDriver app, string name)
    {
        foreach (var mode in new[] { "Dark", "Light" })
        {
            app.SetMode(mode);
            Thread.Sleep(700);
            AppDriver.Shot($"{name}-{mode.ToLowerInvariant()}", app.Window);
        }
    }

    private static AutomationElement[] All(AppDriver app, string id) => app.Window.FindAllDescendants(c => c.ByAutomationId(id));
    private static AutomationElement Row(AppDriver app, string id, string name) => AppDriver.Until($"the row {name}", () => All(app, id).FirstOrDefault(r => r.Properties.Name.ValueOrDefault == name));

    private static async Task<AppDriver> StartAsync()
    {
        Environment.SetEnvironmentVariable("FONDATION_ENABLE_REPLAY", "1");
        AppDriver.Patience = 20;
        AppDriver.StartFresh();
        Files();
        var app = new AppDriver();
        AppDriver.Until("the daemon the app starts", () => File.Exists(Path.Combine(AppDriver.Home, "data", "daemon.json")), 90);
        app.Text("No projects yet");
        app.Window.Patterns.Window.Pattern.SetWindowVisualState(FlaUI.Core.Definitions.WindowVisualState.Maximized);
        await AppDriver.Dispatch(new { type = "create_project", project_id = "prj_shop", name = "web-shop", root_path = Folder });
        await AppDriver.Dispatch(new
        {
            type = "create_thread", thread_id = Main, project_id = "prj_shop", title = "Read the cart", provider_instance_id = "replay", model_id = (string?)null, runtime_mode = "auto", interaction_mode = "default",
            use_worktree = false, base_branch = "main",
        });
        // Side chats take the provider that needs no account. The app reads the settings when it starts.
        await AppDriver.Api(HttpMethod.Put, "/api/settings", new { default_provider_instance_id = "replay" });
        app.Quit();
        AppDriver.Until("the end of the daemon", () => Process.GetProcessesByName("fondationd").Length + Process.GetProcessesByName("fondationd-launcher").Length == 0, 20);
        app.Dispose();
        app = new AppDriver();
        app.Window.Patterns.Window.Pattern.SetWindowVisualState(FlaUI.Core.Definitions.WindowVisualState.Maximized);
        AppDriver.Until("the threads", () => app.Window.FindFirstDescendant(Main) is not null, 60);
        await AppDriver.Dispatch(new
        {
            type = "create_thread", thread_id = Child, project_id = "prj_shop", title = "[tester] Run the suite", provider_instance_id = "replay", model_id = (string?)null, runtime_mode = "auto", interaction_mode = "default",
            use_worktree = false, base_branch = (string?)null, parent_thread_id = Main, link_origin = "subagent",
        });
        await Send(Main, "/todo");
        app.Click(Main);
        AppDriver.Until("the answer", () => app.Shows("fd.message.assistant") || app.Window.FindFirstDescendant("fd.plan.card") is not null, 40);
        return app;
    }

    [UiFact]
    public async Task Tabs_files_and_a_terminal()
    {
        using var app = await StartAsync();
        Guard(app, () =>
        {
            // The list of surfaces, by the keyboard.
            AppDriver.ToFront(app.Window);
            app.Click("fd.panel.newTab");
            app.Find("fd.panel.launcher");
            Both(app, "launcher");
            // The pictures opened the settings, which took the keyboard.
            app.Find("fd.panel.launcher.diff").Focus();
            Keyboard.Type(VirtualKeyShort.DOWN);
            Thread.Sleep(200);
            AppDriver.ShotHere("launcher-second", app.Window);
            Keyboard.Type(VirtualKeyShort.KEY_F);
            app.Find("fd.files.query");
            Row(app, "fd.files.row", "README.md");
            app.Click("fd.files.expand");
            Row(app, "fd.files.row", "total.ts");
            Both(app, "files-tree");
            Row(app, "fd.files.row", "README.md").RightClick();
            Thread.Sleep(500);
            AppDriver.ShotHere("files-menu", app.Window);
            Keyboard.Type(VirtualKeyShort.ESCAPE);

            app.Find("fd.files.query").AsTextBox().Text = "tot";
            Row(app, "fd.files.hit", "src/cart/total.ts");
            app.Find("fd.files.query").AsTextBox().Text = "needle";
            app.Find("fd.files.none");
            app.Click("fd.files.contents");
            app.Find("fd.files.content");
            AppDriver.Shot("files-contents", app.Window);
            All(app, "fd.files.content")[2].AsButton().Invoke();
            AppDriver.Until("the match", () => app.Window.FindFirstDescendant("fd.files.find.count")?.Name.Contains("3 of 12") == true, 15);
            Thread.Sleep(700);
            Both(app, "files-source");
            app.Click("fd.files.beside");
            Thread.Sleep(400);
            AppDriver.Shot("files-beside", app.Window);
            Row(app, "fd.files.row", "README.md").AsButton().Invoke();
            app.Find("fd.files.markdown");
            AppDriver.Shot("files-markdown", app.Window);
            app.Click("fd.files.beside");
            Note("source, search, markdown");

            Thread.Sleep(500);
            app.Click("fd.files.actions");
            Thread.Sleep(400);
            AppDriver.ShotHere("files-actions", app.Window);
            AppDriver.Until("Edit file", () => app.Window.FindFirstDescendant(c => c.ByName("Edit file"))).AsMenuItem().Invoke();
            var editor = app.Find("fd.files.editor").AsTextBox();
            editor.Text = "# Changed here\n";
            AppDriver.Shot("files-editor", app.Window);
            app.Click("fd.files.save");
            app.Find("fd.files.markdown");
            Assert.StartsWith("# Changed here", File.ReadAllText(Path.Combine(Folder, "README.md")));

            foreach (var (file, id) in new[] { ("prices.csv", "fd.files.table"), ("logo.png", "fd.files.image"), ("data.bin", "fd.files.saveAs"), ("page.html", "fd.files.page") })
            {
                AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_P);
                app.Find("fd.files.search");
                Keyboard.Type(file);
                app.Text("Open file " + file);
                Thread.Sleep(300);
                Keyboard.Type(VirtualKeyShort.ENTER);
                AppDriver.Until(file, () => app.Window.FindFirstDescendant("fd.files.name")?.Name == file && app.Window.FindFirstDescendant(id) is not null, 20);
                Thread.Sleep(file == "page.html" ? 2500 : 600);
                AppDriver.Shot("files-" + file.Replace('.', '-'), app.Window);
            }
            Note("table, image, bytes, page");

            // A real shell.
            AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_J);
            app.Find("fd.terminal.input");
            Thread.Sleep(4000);
            var said = AppDriver.Api(HttpMethod.Get, "/api/terminals/term_prj_shop/snapshot").GetAwaiter().GetResult().GetRawText();
            Note(said[..Math.Min(400, said.Length)]);
            Keyboard.Type("echo hello-from-the-pty");
            Keyboard.Type(VirtualKeyShort.ENTER);
            AppDriver.Until("the echo", () => app.Window.FindAllDescendants().Count(e => e.Properties.Name.ValueOrDefault?.Contains("hello-from-the-pty") == true) > 0, 20);
            Thread.Sleep(800);
            Both(app, "terminal");
            app.Click("fd.terminal.split");
            app.Find("fd.terminal.layout");
            Thread.Sleep(1500);
            AppDriver.Shot("terminal-split", app.Window);
            app.Click("fd.terminal.close");
            Thread.Sleep(600);
            AppDriver.ShotHere("terminal-close-question", app.Window);
            AppDriver.Until("Close Terminal", () => app.Window.FindAllDescendants(c => c.ByName("Close Terminal")).LastOrDefault(b => b.Properties.IsEnabled.ValueOrDefault && b.ControlType == FlaUI.Core.Definitions.ControlType.Button && b.Properties.AutomationId.ValueOrDefault != "fd.terminal.close")).AsButton().Invoke();
            AppDriver.Until("one terminal left", () => app.Window.FindFirstDescendant("fd.terminal.layout") is null);
            Note("terminal");

            // The menu of a tab, and closing.
            app.Find("fd.panel.tab.files").RightClick();
            Thread.Sleep(400);
            AppDriver.ShotHere("tab-menu", app.Window);
            AppDriver.Until("Close others", () => app.Window.FindFirstDescendant(c => c.ByName("Close others"))).AsMenuItem().Invoke();
            AppDriver.Until("one tab", () => app.Window.FindFirstDescendant("fd.panel.tab.terminal") is null && app.Shows("fd.panel.tab.files"));
            app.Find("fd.files.query");
        });
        app.Quit();
    }

    [UiFact]
    public async Task The_side_chat_and_the_details()
    {
        using var app = await StartAsync();
        await File.WriteAllTextAsync(Path.Combine(Folder, "fondation.json"), """{"scripts":[{"name":"Dev server","command":"npm run dev"}]}""");
        Guard(app, () =>
        {
            AppDriver.ToFront(app.Window);
            // The card stands at the right while the panel is closed.
            app.MouseClick("fd.panel.hide");
            app.Find("fd.envcard");
            AppDriver.Until("the branch", () => app.Window.FindFirstDescendant("fd.envcard.branch")?.Name == "Branch: main", 20);
            Both(app, "details");
            app.Find("fd.envcard").RightClick();
            Thread.Sleep(400);
            AppDriver.ShotHere("details-menu", app.Window);
            foreach (var part in new[] { "Agent tasks", "Usage limits", "Context window", "Machine load" })
            {
                AppDriver.Until(part, () => app.Window.FindFirstDescendant(c => c.ByName(part))).Click();
                Thread.Sleep(400);
                if (part != "Machine load") app.Find("fd.envcard").RightClick();
                Thread.Sleep(400);
            }
            app.Click("fd.envcard.tasks");
            AppDriver.Until("the tasks", () => app.Window.FindFirstDescendant(c => c.ByName("Completed")) is not null, 20);
            Thread.Sleep(2500);
            AppDriver.Shot("details-all", app.Window);
            app.Click("fd.envcard.runOn");
            Thread.Sleep(400);
            AppDriver.ShotHere("details-run-on", app.Window);
            Keyboard.Type(VirtualKeyShort.ESCAPE);
            app.Click("fd.envcard.branch");
            Thread.Sleep(500);
            AppDriver.ShotHere("details-branches", app.Window);
            Keyboard.Type(VirtualKeyShort.ESCAPE);
            AppDriver.Keys(Ctrl, Shift, VirtualKeyShort.KEY_B);
            AppDriver.Until("the card away", () => !app.Shows("fd.envcard"));
            Note("the card");

            // Someone checked out another branch meanwhile.
            Git("checkout other");
            AppDriver.Keys(Ctrl, Shift, VirtualKeyShort.KEY_B);
            app.Find("fd.banner.branch");
            Both(app, "branch-changed");
            app.Find("fd.banner.branch").FindFirstDescendant(c => c.ByName("Restore branch"))!.AsButton().Invoke();
            var change = AppDriver.Until("the question", () => app.Window.FindFirstDescendant(c => c.ByName("Switch branch").And(c.ByControlType(FlaUI.Core.Definitions.ControlType.Button))));
            Thread.Sleep(500);
            AppDriver.ShotHere("branch-restore", app.Window);
            change.AsButton().Invoke();
            AppDriver.Until("the branch back", () => app.Window.FindFirstDescendant("fd.banner.branch") is null && app.Window.FindFirstDescendant("fd.envcard.branch")?.Name == "Branch: main", 20);
            AppDriver.Keys(Ctrl, Shift, VirtualKeyShort.KEY_B);
            AppDriver.Until("the card away again", () => !app.Shows("fd.envcard"));
            Note("the branch");

            // Over the open panel, under its button.
            AppDriver.Keys(Alt, VirtualKeyShort.KEY_B);
            app.Find("fd.panel.hide");
            AppDriver.Keys(Ctrl, Shift, VirtualKeyShort.KEY_B);
            app.Find("fd.envcard.pin");
            Thread.Sleep(500);
            Both(app, "details-peek");
            Keyboard.Type(VirtualKeyShort.ESCAPE);
            AppDriver.Until("the card closed by Escape", () => !app.Shows("fd.envcard"));
            Note("the card over the panel");

            // The side chat.
            app.Find("fd.composer.field").Focus();
            Keyboard.Type("/side Why this library?");
            Thread.Sleep(500);
            Keyboard.Type(VirtualKeyShort.ENTER);
            app.Find("fd.side.field");
            AppDriver.Until("its answer", () => app.Find("fd.side").FindAllDescendants().Any(e => e.Properties.Name.ValueOrDefault?.Contains("[Replay]") == true), 40);
            Thread.Sleep(800);
            Both(app, "side-chat");
            app.Find("fd.side.field").AsTextBox().Text = "/question";
            app.Click("fd.side.send");
            AppDriver.Until("the question of the side chat", () => app.Find("fd.side").FindFirstDescendant("fd.question.card") is not null, 40);
            Thread.Sleep(600);
            AppDriver.Shot("side-chat-question", app.Window);
            app.Find("fd.side.field").AsTextBox().Text = "The fast one";
            app.Click("fd.side.send");
            AppDriver.Until("the question answered", () => app.Find("fd.side").FindFirstDescendant("fd.question.card") is null, 40);
            AppDriver.Until("the answer in the side chat", () => app.Find("fd.side").FindAllDescendants().Any(e => e.Properties.Name.ValueOrDefault?.Contains("The fast one") == true), 40);
            Thread.Sleep(800);
            AppDriver.Shot("side-chat-answered", app.Window);
            app.Click("fd.side.add");
            AppDriver.Until("the mention", () => app.Find("fd.composer.field").AsTextBox().Text.Contains("@side-chat:"));
            app.Click("fd.side.delete");
            Thread.Sleep(600);
            AppDriver.ShotHere("side-chat-delete", app.Window);
            AppDriver.Until("Delete", () => app.Window.FindFirstDescendant(c => c.ByName("Delete"))).AsButton().Invoke();
            AppDriver.Until("the side chat empty", () => app.Find("fd.side.title").Name == "Side chat");
            Note("the side chat");

            // The advanced interface: every surface, and the row of git in the card.
            app.SetAdvanced(true);
            app.CloseSettings();
            app.Click("fd.panel.newTab");
            app.Find("fd.panel.launcher.agents");
            Both(app, "launcher-advanced");
            app.MouseClick("fd.panel.hide");
            // The card was put away above.
            app.Click("fd.details.toggle");
            app.Find("fd.envcard");
            Thread.Sleep(600);
            AppDriver.Shot("details-advanced", app.Window);
        });
        app.Quit();
    }

    /// <summary>Text at 150 percent and a contrast theme: nothing is cut off, nothing loses its edges.</summary>
    [UiFact]
    public async Task The_panel_and_the_requests_with_large_text_and_a_contrast_theme()
    {
        using (var app = await StartAsync()) app.Quit();
        AppDriver.Until("the end of the daemon", () => Process.GetProcessesByName("fondationd").Length == 0, 20);
        SightUiTest.Each((app, name) => Guard(app, () =>
        {
            app.Window.Patterns.Window.Pattern.SetWindowVisualState(FlaUI.Core.Definitions.WindowVisualState.Maximized);
            app.Click(Main);
            Thread.Sleep(1500);
            Send(Child, "/question form").GetAwaiter().GetResult();
            AppDriver.ToFront(app.Window);
            app.MouseClick("fd.panel.hide");
            app.Find("fd.envcard");
            Thread.Sleep(1500);
            AppDriver.Shot(name + "-details-and-child", app.Window);
            app.Click(Child);
            app.Find("fd.question.section");
            Thread.Sleep(600);
            AppDriver.Shot(name + "-form", app.Window);
            app.MouseClick("fd.bell");
            app.Find("fd.inbox");
            AppDriver.Shot(name + "-inbox", app.Window);
            Keyboard.Type(VirtualKeyShort.ESCAPE);
            app.Click("fd.question.dismiss");
            AppDriver.Until("the form gone", () => app.Window.FindFirstDescendant("fd.question.section") is null);
            Send(Child, "/approve").GetAwaiter().GetResult();
            app.Find("fd.approval.card");
            AppDriver.Keys(Alt, VirtualKeyShort.KEY_B);
            app.Find("fd.panel.hide");
            AppDriver.Keys(Alt, VirtualKeyShort.KEY_F);
            Row(app, "fd.files.row", "README.md").AsButton().Invoke();
            app.Find("fd.files.markdown");
            app.Click("fd.files.rendered");
            app.Find("fd.files.source");
            app.Click("fd.files.beside");
            Thread.Sleep(600);
            AppDriver.Shot(name + "-files-and-approval", app.Window);
            AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_J);
            app.Find("fd.terminal.input");
            Thread.Sleep(3000);
            AppDriver.Shot(name + "-terminal", app.Window);
            app.Click("fd.approval.approve");
            AppDriver.Until("the approval gone", () => app.Window.FindFirstDescendant("fd.approval.card") is null);
            Note(name);
        }));
    }
}
