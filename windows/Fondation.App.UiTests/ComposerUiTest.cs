using System.Diagnostics;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;
using Xunit.Abstractions;

namespace Fondation.App.UiTests;

/// <summary>
/// The composer against a real fondationd whose agent is <see cref="FakeClaude"/>: the page of a new chat, the
/// menus of the field, models, files, stash, drafts, a turn, the queue. Pictures in light and dark.
/// </summary>
public sealed class ComposerUiTest(ITestOutputHelper output)
{
    private const VirtualKeyShort Ctrl = VirtualKeyShort.CONTROL, Shift = VirtualKeyShort.SHIFT, Enter = VirtualKeyShort.ENTER;
    private static readonly string Code = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "code");

    private void Note(string text) => output.WriteLine($"{DateTime.Now:HH:mm:ss} {text}");

    [UiFact]
    public async Task A_message_is_written_with_its_options_sent_queued_and_kept()
    {
        AppDriver.StartFresh();
        FakeClaude.Install();
        using var app = new AppDriver();
        try
        {
            await Start(app);
            Home(app);
            Menus(app);
            Files(app);
            Models(app);
            Stash(app);
            await Send(app);
            Queue(app);
            await Drafts(app);
            await Bars(app);
            await Actions(app);
            Reply(app);
            Triage(app);
            Repositories(app);
        }
        catch
        {
            AppDriver.Shot("composer-failure", app.Window);
            throw;
        }
        app.Quit();
    }

    /// <summary>Quit while something is written, then with a panel open: the text is there at the next start.</summary>
    [UiFact]
    public async Task What_is_written_is_there_after_quit()
    {
        AppDriver.StartFresh();
        FakeClaude.Install();
        using (var app = new AppDriver())
        {
            await Start(app);
            app.Quit();
            Note("quit at once");
        }
        using (var app = new AppDriver())
        {
            Wide(app);
            Write(app, "Half a thought");
            app.Quit();
            Note("quit with a draft");
        }
        using (var app = new AppDriver())
        {
            Wide(app);
            AppDriver.Until("the draft of before", () => Field(app) == "Half a thought");
            app.Click("fd.composer.model");
            Pop(app, "fd.model.picker");
            Escape();
            app.Quit();
            Note("quit after a panel");
        }
        using (var app = new AppDriver())
        {
            Wide(app);
            Pick(app, "prj_2");
            await AppDriver.CreateThread("thr_quit", "prj_1", "A thread", "claude-default");
            app.Click("thr_quit");
            AppDriver.Until("the thread", () => app.Find("thr_quit").ItemStatus == "selected");
            app.Quit();
            Note("quit in a thread");
        }
    }

    /// <summary>A contrast theme and text at 150 percent: the page of a new chat, the sidebar, a thread.</summary>
    [UiFact]
    public async Task The_composer_holds_with_large_text_and_a_contrast_theme()
    {
        AppDriver.StartFresh();
        FakeClaude.Install();
        var key = Microsoft.Win32.Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Accessibility");
        try
        {
            key.SetValue("TextScaleFactor", 150, Microsoft.Win32.RegistryValueKind.DWord);
            using (var app = new AppDriver())
            {
                await Start(app);
                Sight(app, "large-text");
                app.Quit();
            }
            key.DeleteValue("TextScaleFactor");
            SightUiTest.Contrast(true);
            using (var app = new AppDriver())
            {
                Sight(app, "contrast");
                app.Quit();
            }
        }
        finally
        {
            key.DeleteValue("TextScaleFactor", false);
            SightUiTest.Contrast(false);
        }
    }

    private static void Sight(AppDriver app, string name)
    {
        Wide(app);
        AppDriver.Shot("composer-" + name + "-home", app.Window);
        Write(app, "/");
        Thread.Sleep(800);
        AppDriver.Shot("composer-" + name + "-menu", app.Window);
        Escape();
        Empty(app);
        app.Click("fd.composer.model");
        Pop(app, "fd.model.picker");
        AppDriver.Shot("composer-" + name + "-models", app.Window);
        Escape();
        Write(app, "Say hello " + name);
        Keyboard.Type(Enter);
        AppDriver.Until("the answer", () => app.Window.FindAllDescendants().Any(e => e.Properties.Name.ValueOrDefault?.Contains("You asked: Say hello " + name) == true));
        AppDriver.Shot("composer-" + name + "-thread", app.Window);
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_N);
        app.Find("fd.home.title");
    }

    private static void Run(string program, string arguments, string folder)
    {
        using var p = Process.Start(new ProcessStartInfo(program, arguments) { UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = folder })!;
        p.WaitForExit();
        Assert.True(p.ExitCode == 0, $"{program} {arguments}: {p.ExitCode}");
    }

    /// <summary>The tests of a run share the folder of the account.</summary>
    private static void Repository(string folder, string files)
    {
        if (Directory.Exists(Path.Combine(folder, ".git"))) return;
        Run("git", "init -q -b main", folder);
        Run("git", "add " + files, folder);
        Run("git", "-c user.name=Test -c user.email=test@example.invalid commit -q -m First", folder);
    }

    private async Task Start(AppDriver app)
    {
        AppDriver.Until("the daemon the app starts", () => File.Exists(Path.Combine(AppDriver.Home, "data", "daemon.json")), 90);
        app.Find("fd.empty.addProject");
        app.SetMode("Dark");
        AppDriver.Shot("composer-01-no-project-dark", app.Window);
        var shop = Path.Combine(Code, "web-shop");
        Directory.CreateDirectory(Path.Combine(shop, "src"));
        foreach (var f in new[] { "README.md", @"src\checkout.ts", @"src\cart.ts", @"src\address.ts" }) File.WriteAllText(Path.Combine(shop, f), "// " + f);
        Repository(shop, "README.md src");
        if (!File.Exists(Path.Combine(shop, ".git", "refs", "heads", "fix", "address"))) Run("git", "branch fix/address", shop);
        Directory.CreateDirectory(Path.Combine(Code, "api-server"));
        foreach (var name in new[] { "gateway", "accounts" })
        {
            var inner = Path.Combine(Code, "api-server", name);
            Directory.CreateDirectory(inner);
            File.WriteAllText(Path.Combine(inner, "README.md"), name);
            Repository(inner, "README.md");
        }
        await AppDriver.Dispatch(new { type = "create_project", project_id = "prj_1", name = "web-shop", root_path = shop });
        await AppDriver.Dispatch(new { type = "create_project", project_id = "prj_2", name = "api-server", root_path = Path.Combine(Code, "api-server") });
        // Beside the open panel the column is narrow: one line until it is asked for.
        app.Find("fd.composer.expand");
        AppDriver.Shot("composer-02-narrow-dark", app.Window);
        app.MouseClick("fd.panel.hide");
        app.Find("fd.composer.field");
        Note("projects made");
    }

    private static AutomationElement Pop(AppDriver app, string id) => AppDriver.Until("the element " + id, () => app.Window.FindFirstDescendant(id) ?? app.Window.Automation.GetDesktop().FindFirstDescendant(id), 20);

    private static void Escape() => AppDriver.Keys(VirtualKeyShort.ESCAPE);

    private static string Field(AppDriver app) => app.Find("fd.composer.field").AsTextBox().Text.Replace('\r', '\n').TrimEnd('\n');

    /// <summary>A new start has the panel open: beside it the composer is one line.</summary>
    private static void Wide(AppDriver app)
    {
        AppDriver.Until("the composer", () => app.Shows("fd.composer.field") || app.Shows("fd.composer.expand"));
        if (app.Shows("fd.panel.hide")) app.MouseClick("fd.panel.hide");
        app.Find("fd.composer.field");
    }

    private static void Write(AppDriver app, string text)
    {
        AppDriver.ToFront(app.Window);
        app.MouseClick("fd.composer.field");
        Keyboard.Type(text);
        Thread.Sleep(400);
    }

    private static void Empty(AppDriver app)
    {
        app.MouseClick("fd.composer.field");
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_A);
        Keyboard.Type(VirtualKeyShort.DELETE);
        AppDriver.Until("an empty field", () => Field(app).Length == 0);
    }

    private static void Pick(AppDriver app, string project)
    {
        app.Click("fd.home.project");
        Pop(app, "fd.projectPicker.search");
        Pop(app, "fd.projectPicker." + project).AsButton().Invoke();
        Thread.Sleep(600);
    }

    private void Home(AppDriver app)
    {
        AppDriver.Until("the page of a new chat", () => app.Shows("fd.home.title"));
        app.Click("fd.home.project");
        Pop(app, "fd.projectPicker.search");
        AppDriver.Shot("composer-02b-projects-dark", app.Window);
        Escape();
        Pick(app, "prj_1");
        AppDriver.Until("the project in the title", () => app.Find("fd.home.title").Name.EndsWith("web-shop", StringComparison.Ordinal));
        AppDriver.Until("the branch", () => app.Find("fd.home.branch").Name == "Branch: main");
        AppDriver.Shot("composer-03-home-dark", app.Window);
        app.Click("fd.home.branch");
        Pop(app, "fd.branch.search");
        AppDriver.Shot("composer-04-branches-dark", app.Window);
        Escape();
        app.SetMode("Light");
        AppDriver.Shot("composer-05-home-light", app.Window);
        app.SetMode("Dark");
        Note("the page of a new chat");
    }

    private void Menus(AppDriver app)
    {
        Write(app, "Look at @che");
        AppDriver.Until("the files", () => app.Window.FindFirstDescendant(c => c.ByName("checkout.ts")) is not null || app.Window.FindAllDescendants().Any(e => e.Properties.Name.ValueOrDefault?.Contains("checkout.ts") == true));
        AppDriver.Shot("composer-06-files-dark", app.Window);
        Keyboard.Type(Enter);
        AppDriver.Until("the path in the text", () => Field(app).Contains("checkout.ts"));
        Assert.StartsWith("Look at ", Field(app));
        Empty(app);
        Write(app, "/");
        Thread.Sleep(800);
        AppDriver.Shot("composer-07-commands-dark", app.Window);
        Escape();
        Assert.Equal("/", Field(app));
        Empty(app);
        Note("the menus of the field");
    }

    private void Files(AppDriver app)
    {
        var folder = Path.Combine(Path.GetTempPath(), "composer-clip");
        Directory.CreateDirectory(folder);
        var script = Path.Combine(folder, "clip.ps1");
        File.WriteAllText(script, """
            param([string]$What)
            Add-Type -AssemblyName System.Windows.Forms, System.Drawing
            if ($What -eq 'text') { [Windows.Forms.Clipboard]::SetText((1..900 | ForEach-Object { "line $_ of a long log of the server" }) -join "`r`n") }
            else {
              $b = New-Object Drawing.Bitmap 320, 200; $g = [Drawing.Graphics]::FromImage($b); $g.Clear([Drawing.Color]::SteelBlue); $g.FillEllipse([Drawing.Brushes]::Gold, 100, 40, 120, 120)
              [Windows.Forms.Clipboard]::SetImage($b)
            }
            """);
        void Paste(string what)
        {
            Run("powershell", $"-NoProfile -STA -ExecutionPolicy Bypass -File \"{script}\" {what}", folder);
            AppDriver.ToFront(app.Window);
            app.MouseClick("fd.composer.field");
            AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_V);
        }
        Paste("text");
        AppDriver.Until("the long text as a file", () => app.Window.FindAllDescendants(c => c.ByAutomationId("fd.composer.attach.file")).Length == 1);
        Assert.Equal("", Field(app));
        Paste("image");
        AppDriver.Until("the picture", () => app.Window.FindAllDescendants(c => c.ByAutomationId("fd.composer.attach.file")).Length == 2);
        AppDriver.Shot("composer-08-attachments-dark", app.Window);
        Thread.Sleep(1500);
        AppDriver.Shot("composer-09-attachments-still-dark", app.Window);
        app.Click("fd.composer.attach.remove");
        AppDriver.Until("one file less", () => app.Window.FindAllDescendants(c => c.ByAutomationId("fd.composer.attach.file")).Length == 1);

        app.Click("fd.composer.attach");
        Pop(app, "fd.attach.files");
        AppDriver.Shot("composer-10-add-dark", app.Window);
        Pop(app, "fd.attach.permissions").AsButton().Invoke();
        Pop(app, "fd.permissions");
        AppDriver.Shot("composer-11-permissions-simple-dark", app.Window);
        Escape();
        Note("files and the menu +");
    }

    private void Models(AppDriver app)
    {
        AppDriver.Keys(Ctrl, Shift, VirtualKeyShort.KEY_M);
        Pop(app, "fd.model.picker");
        AppDriver.Shot("composer-12-models-minimal-dark", app.Window);
        Escape();
        app.OpenSettings("general");
        AppDriver.Until("the switch of the advanced interface", () => app.Window.FindFirstDescendant("fd.settings.advanced")).AsToggleButton().Toggle();
        app.CloseSettings();
        AppDriver.ToFront(app.Window);
        app.Find("fd.home.workspace");
        app.Click("fd.home.workspace");
        Pop(app, "fd.workspace.new");
        AppDriver.Shot("composer-13-workspace-dark", app.Window);
        Escape();
        app.Click("fd.composer.model");
        Pop(app, "fd.model.search");
        AppDriver.Shot("composer-14-models-full-dark", app.Window);
        Pop(app, "fd.model.effort.high").AsButton().Invoke();
        AppDriver.Until("the effort", () => Pop(app, "fd.model.effort.high").ItemStatus == "selected");
        Escape();
        app.Click("fd.composer.attach");
        Pop(app, "fd.attach.permissions").AsButton().Invoke();
        Pop(app, "fd.permission.full_access").AsButton().Invoke();
        app.Find("fd.composer.risk");
        AppDriver.Shot("composer-15-full-access-dark", app.Window);
        app.SetMode("Light");
        app.Click("fd.composer.model");
        Pop(app, "fd.model.search");
        AppDriver.Shot("composer-16-models-full-light", app.Window);
        Escape();
        Note("models, effort, permissions");
    }

    private void Stash(AppDriver app)
    {
        Write(app, "Explain the discount rules of the cart");
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_S);
        AppDriver.Until("the prompt aside", () => Field(app).Length == 0);
        app.Find("fd.composer.stash");
        AppDriver.Shot("composer-17-stash-tab-light", app.Window);
        app.Click("fd.composer.stash");
        app.Find("fd.composer.stash.item");
        AppDriver.Shot("composer-18-stash-light", app.Window);
        app.SetMode("Dark");
        app.Click("fd.composer.stash.item");
        AppDriver.Until("the prompt back", () => Field(app) == "Explain the discount rules of the cart");
        Assert.Single(app.Window.FindAllDescendants(c => c.ByAutomationId("fd.composer.attach.file")));
        app.Click("fd.composer.attach.remove");
        Empty(app);
        Note("the stash");
    }

    private static async Task<string> Threads() => (await AppDriver.Api(HttpMethod.Get, "/api/shell")).GetProperty("active_threads").GetRawText();

    private async Task Send(AppDriver app)
    {
        Write(app, "Why does the checkout lose the address?");
        AppDriver.Keys(Shift, Enter);
        Keyboard.Type("Look in src first.");
        AppDriver.Shot("composer-19-written-dark", app.Window);
        Keyboard.Type(Enter);
        AppDriver.Until("the thread", () => !app.Shows("fd.home.title"));
        AppDriver.Until("the answer", () => app.Window.FindAllDescendants().Any(e => e.Properties.Name.ValueOrDefault?.Contains("You asked: Why does") == true));
        Assert.Equal("", Field(app));
        Assert.Contains("full_access", await Threads());
        AppDriver.Shot("composer-20-answered-dark", app.Window);
        Note("sent and answered");
    }

    private void Queue(AppDriver app)
    {
        Write(app, "Run the tests slowly");
        Keyboard.Type(Enter);
        app.Find("fd.composer.stop");
        AppDriver.Shot("composer-21-working-dark", app.Window);
        foreach (var words in new[] { "Then update the readme", "And write the release note" })
        {
            Write(app, words);
            app.Click("fd.composer.send");
            AppDriver.Until("the field empty", () => Field(app).Length == 0);
        }
        Write(app, "After that, the changelog");
        AppDriver.Keys(Ctrl, Enter);
        AppDriver.Until("the field empty", () => Field(app).Length == 0);
        app.Find("fd.composer.queue.item");
        AppDriver.Shot("composer-22-queue-dark", app.Window);
        app.SetMode("Light");
        AppDriver.Shot("composer-23-queue-light", app.Window);
        app.SetMode("Dark");
        app.Click("fd.composer.stop");
        AppDriver.Until("the turn stopped", () => !app.Shows("fd.composer.stop") || app.Shows("fd.composer.queue.item"));
        Note("a queue, and Stop");
    }

    private async Task Drafts(AppDriver app)
    {
        await AppDriver.CreateThread("thr_other", "prj_1", "Another thread", "claude-default");
        app.Click("thr_other");
        AppDriver.Until("the other thread", () => app.Find("thr_other").ItemStatus == "selected");
        Write(app, "Half a thought");
        AppDriver.Shot("composer-24-idle-thread-dark", app.Window);
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_N);
        app.Find("fd.home.title");
        Assert.Equal("", Field(app));
        app.Click("thr_other");
        AppDriver.Until("the draft of the thread", () => Field(app) == "Half a thought");
        Empty(app);
        Note("drafts");
    }

    private async Task Bars(AppDriver app)
    {
        Write(app, "/clear");
        Thread.Sleep(700);
        Keyboard.Type(Enter);
        app.Find("fd.composer.notice.FreshSession");
        AppDriver.Shot("composer-25-fresh-dark", app.Window);
        Empty(app);
        await AppDriver.Api(HttpMethod.Post, "/api/threads/archive", new { thread_ids = new[] { "thr_other" }, archived = true });
        app.Find("fd.composer.archived");
        AppDriver.Shot("composer-26-archived-dark", app.Window);
        app.SetMode("Light");
        AppDriver.Shot("composer-27-archived-light", app.Window);
        app.Click("fd.composer.unarchive");
        app.Find("fd.composer.field");
        Note("the bars over and in place of the composer");
    }

    private async Task Actions(AppDriver app)
    {
        app.SetMode("Dark");
        AppDriver.ToFront(app.Window);
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_N);
        app.Find("fd.home.title");
        AppDriver.Keys(Ctrl, Shift, VirtualKeyShort.F8);
        app.Find("fd.script.name").AsTextBox().Text = "Install";
        Assert.False(app.Find("fd.script.save").IsEnabled);
        app.Find("fd.script.command").AsTextBox().Text = "npm ci";
        app.MouseClick("fd.script.keys");
        AppDriver.Shot("composer-28-action-recording-dark", app.Window);
        AppDriver.Keys(Ctrl, Shift, VirtualKeyShort.KEY_U);
        AppDriver.Until("the shortcut", () => app.Find("fd.script.keys").Name.EndsWith("Ctrl+Shift+U", StringComparison.Ordinal));
        app.Find("fd.script.onWorktree").AsCheckBox().Toggle();
        AppDriver.Shot("composer-29-action-dark", app.Window);
        app.Click("fd.script.save");
        AppDriver.Until("the dialog closed", () => !app.Shows("fd.script.save"));

        app.Click("fd.home.workspace");
        Pop(app, "fd.workspace.new").AsButton().Invoke();
        AppDriver.Until("New worktree", () => app.Find("fd.home.workspace").Name.EndsWith("New worktree", StringComparison.Ordinal));
        Write(app, "Work in a tree of its own");
        Keyboard.Type(Enter);
        app.Find("fd.approve.yes");
        AppDriver.Shot("composer-30-approve-dark", app.Window);
        app.Click("fd.approve.cancel");
        AppDriver.Until("the message back", () => Field(app) == "Work in a tree of its own");
        AppDriver.ToFront(app.Window);
        app.Click("fd.composer.send");
        app.Click("fd.approve.yes");
        AppDriver.Until("the thread", () => !app.Shows("fd.home.title"));
        var folder = "";
        for (var i = 0; i < 80 && folder.Length == 0; i++)
        {
            await Task.Delay(500);
            foreach (var t in (await AppDriver.Api(HttpMethod.Get, "/api/shell")).GetProperty("active_threads").EnumerateArray())
            {
                if (t.TryGetProperty("worktree_path", out var w) && w.GetString() is { Length: > 0 } path) folder = path;
            }
        }
        Assert.True(Directory.Exists(folder), "no worktree: " + folder);
        AppDriver.Shot("composer-31-worktree-dark", app.Window);
        Note("an action, its approval, and a worktree");
    }

    private void Reply(AppDriver app)
    {
        // The buttons of an answer appear under the pointer, and are there for a screen reader.
        var button = AppDriver.Until("Reply", () => app.Window.FindAllDescendants(c => c.ByName("Reply to this response")).FirstOrDefault());
        button.AsButton().Invoke();
        app.Find("fd.composer.notice.Reply");
        AppDriver.Shot("composer-32-reply-dark", app.Window);
        AppDriver.Until("Cancel reply", () => app.Window.FindFirstDescendant(c => c.ByName("Cancel reply"))).AsButton().Invoke();
        AppDriver.Until("no reply", () => !app.Shows("fd.composer.notice.Reply"));
        Note("reply to an answer");
    }

    private void Triage(AppDriver app)
    {
        AppDriver.ToFront(app.Window);
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_K);
        app.Find("fd.palette.search");
        Keyboard.Type("Triage an issue");
        Thread.Sleep(600);
        Keyboard.Type(Enter);
        app.Text("What went wrong?");
        AppDriver.Shot("composer-33-triage-dark", app.Window);
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_N);
        Note("triage");
    }

    private void Repositories(AppDriver app)
    {
        // Triage goes on until a thread opens.
        app.Click("thr_other");
        AppDriver.Until("a thread", () => app.Find("thr_other").ItemStatus == "selected");
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_N);
        app.Find("fd.home.title");
        Pick(app, "prj_2");
        app.Find("fd.home.repositories");
        app.Click("fd.home.repositories");
        Pop(app, "fd.repositories.base");
        AppDriver.Shot("composer-34-repositories-dark", app.Window);
        Pop(app, "fd.repositories.item").AsCheckBox().Toggle();
        AppDriver.Until("one repository", () => app.Window.FindFirstDescendant("fd.home.repositories")?.Name.EndsWith("1 repository", StringComparison.Ordinal) == true);
        Escape();
        Note("the repositories of a worktree");
    }
}
