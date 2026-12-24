using FlaUI.Core.AutomationElements;
using FlaUI.Core.Definitions;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;

// One desktop, one app for the account: a test at a time.
[assembly: CollectionBehavior(DisableTestParallelization = true)]

namespace Fondation.App.UiTests;

/// <summary>Keys, menus, palette, file dialogs, panel, settings sheet, tray and quitting, with real input.</summary>
public sealed class CommandsUiTest
{
    private const VirtualKeyShort Ctrl = VirtualKeyShort.CONTROL, Shift = VirtualKeyShort.SHIFT, Alt = VirtualKeyShort.ALT;

    [UiFact]
    public async Task Everything_is_reached_by_the_keyboard()
    {
        AppDriver.StartFresh();
        var app = new AppDriver();
        try
        {
            await Run(app);
        }
        catch
        {
            if (!app.HasExited) AppDriver.Shot("commands-failure", app.Window);
            throw;
        }
        finally { app.Dispose(); }
    }

    private static async Task Run(AppDriver app)
    {
        AppDriver.Until("the daemon", () => File.Exists(Path.Combine(AppDriver.Home, "data", "daemon.json")), 90);
        var folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "palette project");
        Directory.CreateDirectory(Path.Combine(folder, "src"));
        await File.WriteAllTextAsync(Path.Combine(folder, "src", "checkout.ts"), "export const total = 42;\nexport const needle = total;\n");
        await File.WriteAllTextAsync(Path.Combine(folder, "README.md"), "# Palette project\n\nneedle\n");
        System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("git", "init -q") { WorkingDirectory = folder, CreateNoWindow = true })?.WaitForExit();
        await AppDriver.Dispatch(new { type = "create_project", project_id = "prj_keys", name = "palette-project", root_path = folder });
        await AppDriver.CreateThread("thr_keys_1", "prj_keys", "First of the keys", "claude-default");
        await AppDriver.CreateThread("thr_keys_2", "prj_keys", "Second of the keys", "claude-default");
        app.Find("thr_keys_2");
        app.SetMode("Dark");
        AppDriver.ToFront(app.Window);

        // Jump, next, back.
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_1);
        AppDriver.Until("the first thread", () => app.Find("fd.thread.title").Name == "Second of the keys");
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_2);
        AppDriver.Until("the second thread", () => app.Find("fd.thread.title").Name == "First of the keys");
        AppDriver.Keys(Alt, VirtualKeyShort.LEFT);
        AppDriver.Until("back", () => app.Find("fd.thread.title").Name == "Second of the keys");
        AppDriver.Keys(Alt, VirtualKeyShort.RIGHT);
        AppDriver.Until("forward", () => app.Find("fd.thread.title").Name == "First of the keys");

        // The palette.
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_K);
        app.Find("fd.palette.search");
        AppDriver.Shot("palette-dark", app.Window);
        Keyboard.Type("theme");
        app.Find("fd.palette.theme");
        AppDriver.Shot("palette-query-dark", app.Window);
        Keyboard.Type(VirtualKeyShort.ENTER);
        app.Find("fd.palette.theme:rose");
        AppDriver.Shot("palette-submenu-dark", app.Window);
        Keyboard.Type(VirtualKeyShort.BACK);
        app.Find("fd.palette.new");
        Keyboard.Type(VirtualKeyShort.ESCAPE);
        AppDriver.Until("the palette closed", () => !app.Shows("fd.palette.search"));

        // Files, and the lines in them.
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_P);
        app.Find("fd.files.search");
        app.Text("Open file src/checkout.ts");
        AppDriver.Shot("files-dark", app.Window);
        Keyboard.Type(VirtualKeyShort.ESCAPE);
        AppDriver.Keys(Ctrl, Shift, VirtualKeyShort.KEY_F);
        app.Find("fd.files.search");
        Keyboard.Type("needle");
        app.Text("Open file src/checkout.ts:2");
        AppDriver.Until("the count", () => app.Find("fd.files.count").Name == "2 results in 2 files");
        AppDriver.Shot("contents-dark", app.Window);
        Keyboard.Type(VirtualKeyShort.ENTER);
        app.Find("fd.panel.tab.files");

        // The panel: a blank tab, a surface by its letter, close, reopen, maximize.
        app.Find("fd.thread.title");
        AppDriver.ToFront(app.Window);
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_T);
        app.Find("fd.panel.launcher.terminal");
        AppDriver.Shot("panel-launcher-dark", app.Window);
        Keyboard.Type(VirtualKeyShort.KEY_T);
        app.Find("fd.panel.tab.terminal");
        // In the terminal the plain keys go to the program: Ctrl+W closes the tab once the keyboard is elsewhere.
        app.Find("fd.terminal.input");
        app.Find("fd.panel.tab.files").Focus();
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_W);
        AppDriver.Until("the tab closed", () => !app.Shows("fd.panel.tab.terminal"));
        AppDriver.Keys(Ctrl, Shift, VirtualKeyShort.KEY_T);
        app.Find("fd.panel.tab.terminal");
        Thread.Sleep(500);
        app.Find("fd.panel.tab.files").Focus();
        AppDriver.Keys(Alt, VirtualKeyShort.KEY_E);
        AppDriver.Until("the panel maximized", () => !app.Shows("fd.thread.title"));
        AppDriver.Shot("panel-maximized-dark", app.Window);
        AppDriver.Keys(Alt, VirtualKeyShort.KEY_E);
        app.Find("fd.thread.title");
        AppDriver.Keys(Alt, VirtualKeyShort.KEY_B);
        AppDriver.Until("the panel closed", () => !app.Shows("fd.panel.hide"));

        // A toast, and the thread as a link in the clipboard.
        AppDriver.Keys(Ctrl, Shift, VirtualKeyShort.KEY_C);
        app.Find("fd.toast");
        AppDriver.Shot("toast-dark", app.Window);

        // A page over the conversation, and back.
        app.Click("fd.menu");
        var go = AppDriver.Until("the menu Go", () => app.Window.Automation.GetDesktop().FindFirstDescendant("fd.menu.go"));
        AppDriver.Shot("menu-dark", app.Window);
        go.Patterns.ExpandCollapse.Pattern.Expand();
        AppDriver.Until("the item Health", () => app.Window.Automation.GetDesktop().FindFirstDescendant("fd.menu.health")).AsMenuItem().Invoke();
        AppDriver.Until("the page", () => app.Find("fd.page.title").Name == "Health");
        AppDriver.Keys(Ctrl, VirtualKeyShort.OEM_4);
        app.Find("fd.thread.title");

        // The edge of the sidebar with the keyboard, and as a screen reader does.
        var edge = app.Find("fd.sidebar.grip").Patterns.RangeValue.Pattern;
        var width = edge.Value.Value;
        app.Find("fd.sidebar.grip").Focus();
        Keyboard.Type(VirtualKeyShort.RIGHT);
        AppDriver.Until("20 wider", () => edge.Value.Value == width + 20);
        edge.SetValue(255);

        // Settings by its key, a result of the search, and a shortcut recorded.
        AppDriver.ToFront(app.Window);
        AppDriver.Keys(Ctrl, VirtualKeyShort.OEM_COMMA);
        app.Find("fd.settings.view");
        app.Click("fd.settings.nav.general");
        app.SetAdvanced(true);
        app.Find("fd.settings.nav.data");
        app.Find("fd.settings.search").Focus();
        Keyboard.Type("shortcut");
        app.Click("fd.settings.result.keybindings.Shortcuts");
        app.Find("fd.keys.search");
        Thread.Sleep(500);
        AppDriver.Shot("keybindings-dark", app.Window);
        app.Find("fd.keys.search").Focus();
        Keyboard.Type("cycle host");
        AppDriver.Until("no row", () => !app.Shows("fd.keys.row.sidebar.toggle"));
        app.Find("fd.keys.search").AsTextBox().Text = "sidebar";
        app.Click("fd.keys.edit.sidebar.toggle");
        app.Text("Press shortcut");
        AppDriver.Keys(Ctrl, Shift, VirtualKeyShort.KEY_Y);
        AppDriver.Until("the new key", () => app.Find("fd.keys.edit.sidebar.toggle").Name.EndsWith("Ctrl+Shift+Y"));
        app.Click("fd.keys.when.sidebar.toggle");
        AppDriver.Until("the clause editor", () => app.Window.Automation.GetDesktop().FindFirstDescendant("fd.when.text"));
        AppDriver.Shot("when-dark", app.Window);
        Keyboard.Type(VirtualKeyShort.ESCAPE);
        Thread.Sleep(300);
        app.Find("fd.settings.view");
        app.SetMode("Light");
        app.OpenSettings("general");
        app.Find("fd.settings.search").Focus();
        Keyboard.Type("shortcut");
        app.Click("fd.settings.result.keybindings.Shortcuts");
        Thread.Sleep(500);
        AppDriver.Shot("keybindings-light", app.Window);
        app.CloseSettings();
        AppDriver.ToFront(app.Window);
        AppDriver.Keys(Ctrl, Shift, VirtualKeyShort.KEY_Y);
        AppDriver.Until("the sidebar gone", () => !app.Shows("thr_keys_1"));
        AppDriver.Keys(Ctrl, Shift, VirtualKeyShort.KEY_Y);
        app.Find("thr_keys_1");
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_K);
        app.Find("fd.palette.search");
        AppDriver.Shot("palette-light", app.Window);
        Keyboard.Type(VirtualKeyShort.ESCAPE);

        // F6 goes from pane to pane.
        AppDriver.Keys(VirtualKeyShort.F6);
        var first = app.Window.Automation.FocusedElement();
        AppDriver.Keys(VirtualKeyShort.F6);
        Assert.NotEqual(first.BoundingRectangle, app.Window.Automation.FocusedElement().BoundingRectangle);

        // Closed, the app stays; a second start shows the window of the first and opens what it is asked to.
        app.Window.Close();
        AppDriver.Until("the window hidden", () => app.Windows.All(w => w.IsOffscreen || w.Title != "Fondation"));
        Assert.False(app.HasExited);
        using (var second = System.Diagnostics.Process.Start(AppDriver.Program, "fondation://thread/thr_keys_2")) second.WaitForExit(15_000);
        AppDriver.Until("the window again", () => app.Shows("thr_keys_1"));
        AppDriver.Until("the thread of the link", () => app.Find("fd.thread.title").Name == "Second of the keys");

        // One Ctrl+Q asks, two quit.
        AppDriver.ToFront(app.Window);
        AppDriver.Keys(Ctrl, VirtualKeyShort.KEY_Q);
        app.Find("fd.quit.hint");
        AppDriver.Shot("quit-hint-light", app.Window);
        Assert.False(app.HasExited);
        app.Quit();
    }
}
