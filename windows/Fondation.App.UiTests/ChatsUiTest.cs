using FlaUI.Core.AutomationElements;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;
using Xunit.Abstractions;

namespace Fondation.App.UiTests;

/// <summary>
/// The threads of the sidebar against a real fondationd: sections, menus, dialogs, drag, undo, folders, Add project.
/// Pictures in light and dark.
/// </summary>
public sealed class ChatsUiTest(ITestOutputHelper output)
{
    private void Note(string text) => output.WriteLine($"{DateTime.Now:HH:mm:ss} {text}");

    [UiFact]
    public async Task Threads_are_sorted_moved_put_away_and_brought_back()
    {
        AppDriver.StartFresh();
        using var app = new AppDriver();
        try
        {
            await Seed(app);
            Simple(app);
            await Menus(app);
            await Moves(app);
            Folders(app);
            AddProject(app);
            Layout(app);
            Icons(app);
        }
        catch
        {
            AppDriver.Shot("chats-failure", app.Window);
            throw;
        }
        app.Quit();
    }

    private static Task Update(string id, bool? pinned = null, string? group = null) => AppDriver.Dispatch(new
    {
        type = "update_thread", thread_id = id, title = (string?)null, provider_instance_id = (string?)null, model_id = (string?)null, runtime_mode = (string?)null,
        interaction_mode = (string?)null, pinned, group_name = group,
    });

    private static async Task Seed(AppDriver app)
    {
        AppDriver.Until("the daemon the app starts", () => File.Exists(Path.Combine(AppDriver.Home, "data", "daemon.json")), 90);
        app.Find("fd.sidebar.addProject");
        app.SetMode("Dark");
        AppDriver.Shot("chats-01-empty-dark", app.Window);
        var folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "code");
        foreach (var (id, name) in new[] { ("prj_c_1", "web-shop"), ("prj_c_2", "Fondation"), ("prj_c_3", "api-server") })
        {
            Directory.CreateDirectory(Path.Combine(folder, name));
            Brand(name, Path.Combine(folder, name));
            await AppDriver.Dispatch(new { type = "create_project", project_id = id, name, root_path = Path.Combine(folder, name) });
        }
        var claude = (await AppDriver.Api(HttpMethod.Get, "/api/providers")).EnumerateArray().First(p => p.GetProperty("driver_kind").GetString() == "claude").GetProperty("instance_id").GetString()!;
        foreach (var (id, project, title) in new[]
        {
            ("thr_old", "prj_c_3", "Remove the unused tables"), ("thr_nap", "prj_c_3", "Upgrade the database driver"), ("thr_g2", "prj_c_1", "Release notes for 2.4"),
            ("thr_g1", "prj_c_1", "Translate the checkout page"), ("thr_3", "prj_c_3", "Rate limits of the public API"), ("thr_2", "prj_c_2", "Sidebar of the Windows app"),
            ("thr_1", "prj_c_1", "Checkout form loses the address when the card is refused"), ("thr_pin", "prj_c_2", "Release plan"),
        }) await AppDriver.CreateThread(id, project, title, claude);
        await Update("thr_pin", pinned: true);
        await Update("thr_g1", group: "Release");
        await Update("thr_g2", group: "Release");
        await AppDriver.Dispatch(new { type = "settle_thread", thread_id = "thr_old", settled = true });
        await AppDriver.Dispatch(new { type = "snooze_thread", thread_id = "thr_nap", snoozed_until_ms = DateTimeOffset.UtcNow.AddHours(20).ToUnixTimeMilliseconds() });
        app.Find("thr_pin");
        AppDriver.Until("the snoozed shelf", () => app.Shows("fd.sidebar.shelf.snoozed"));
    }

    /// <summary>One project brings a picture with wide margins, another a drawing, the third nothing.</summary>
    private static void Brand(string name, string folder)
    {
        if (name == "api-server") File.WriteAllText(Path.Combine(folder, "logo.svg"), "<svg xmlns='http://www.w3.org/2000/svg' width='64' height='64' viewBox='0 0 64 64'><rect width='64' height='64' rx='12' fill='#0f766e'/><path d='M16 24h32M16 40h32' stroke='white' stroke-width='8' stroke-linecap='round'/></svg>");
        if (name != "Fondation") return;
        using var picture = new System.Drawing.Bitmap(128, 128);
        using (var g = System.Drawing.Graphics.FromImage(picture)) g.FillEllipse(System.Drawing.Brushes.Gold, 32, 32, 64, 64);
        picture.Save(Path.Combine(folder, "icon.png"), System.Drawing.Imaging.ImageFormat.Png);
    }

    private static void Advanced(AppDriver app)
    {
        app.OpenSettings("general");
        AppDriver.Until("the switch of the advanced interface", () => app.Window.FindFirstDescendant("fd.settings.advanced")).AsToggleButton().Toggle();
        app.CloseSettings();
        AppDriver.ToFront(app.Window);
    }

    private static void RightClick(AppDriver app, string id)
    {
        Mouse.Click(app.Find(id).GetClickablePoint(), MouseButton.Right);
        Thread.Sleep(500);
    }

    private static AutomationElement Item(AppDriver app, string name) =>
        AppDriver.Until("the menu item " + name, () => app.Window.Automation.GetDesktop().FindFirstDescendant(c => c.ByName(name).And(c.ByControlType(FlaUI.Core.Definitions.ControlType.MenuItem))), 20);

    /// <summary>In a flyout: Windows may give it a window of its own.</summary>
    private static AutomationElement Pop(AppDriver app, string id) => AppDriver.Until("the element " + id, () => app.Window.FindFirstDescendant(id) ?? app.Window.Automation.GetDesktop().FindFirstDescendant(id), 20);

    /// <summary>The rows stay where they are for a second: a thread that wakes moves in the list a moment later.</summary>
    private static void Steady(AppDriver app, params string[] ids)
    {
        string Places() => string.Join(' ', ids.Select(id => app.Find(id).BoundingRectangle.Top));
        AppDriver.Until("rows that stay", () => { var before = Places(); Thread.Sleep(1000); return before == Places(); });
    }

    private static void Escape() => AppDriver.Keys(VirtualKeyShort.ESCAPE);

    private void Simple(AppDriver app)
    {
        app.MouseClick("fd.panel.hide");
        // Without the advanced interface a group is no group, and the menu is short.
        Assert.False(app.Shows("fd.sidebar.group.Release"));
        RightClick(app, "thr_1");
        Item(app, "Rename…");
        Assert.Null(app.Window.Automation.GetDesktop().FindFirstDescendant(c => c.ByName("Organize")));
        AppDriver.Shot("chats-02-simple-menu-dark", app.Window);
        Escape();
        Note("the simple list and its menu");
    }

    private async Task Menus(AppDriver app)
    {
        Advanced(app);
        app.Find("fd.sidebar.group.Release");
        app.Click("thr_1");
        AppDriver.Until("the thread open", () => app.Find("thr_1").ItemStatus == "selected");
        AppDriver.Shot("chats-03-list-dark", app.Window);

        // The row under the pointer has its buttons, then its card.
        AppDriver.MoveMouse(app.Find("thr_2").GetClickablePoint());
        Thread.Sleep(1800);
        using (var picture = FlaUI.Core.Capturing.Capture.Element(app.Window)) picture.ToFile(Path.Combine(Environment.GetEnvironmentVariable("FONDATION_UI_SHOTS") ?? Path.GetTempPath(), "chats-04-hover-dark.png"));

        RightClick(app, "thr_1");
        Item(app, "Organize");
        AppDriver.Shot("chats-05-menu-dark", app.Window);
        Item(app, "Snooze").Click();
        Item(app, "Custom…");
        AppDriver.Shot("chats-06-snooze-menu-dark", app.Window);
        Item(app, "Custom…").Click();
        app.Find("fd.snooze.dialog");
        AppDriver.Shot("chats-07-snooze-dialog-dark", app.Window);
        AppDriver.Until("the word Duration", () => app.Find("fd.snooze.kind").FindFirstDescendant(c => c.ByName("Duration"))).AsButton().Invoke();
        app.Find("fd.snooze.amount").AsTextBox().Text = "0";
        app.Click("fd.snooze.save");
        app.Text("Enter a positive duration.");
        AppDriver.Shot("chats-08-snooze-duration-dark", app.Window);
        app.Find("fd.snooze.amount").AsTextBox().Text = "3";
        app.Click("fd.snooze.save");
        AppDriver.Until("the thread asleep", () => !app.Shows("thr_1"));
        app.Find("fd.sidebar.undo");
        AppDriver.Shot("chats-09-undo-dark", app.Window);
        app.Click("fd.sidebar.undo");
        app.Find("thr_1");
        Note("snoozed for 3 hours, and back with Undo");

        // Several rows with Ctrl, and their menu.
        AppDriver.ToFront(app.Window);
        Steady(app, "thr_1", "thr_2", "thr_3");
        app.MouseClick("thr_1");
        Steady(app, "thr_1", "thr_2", "thr_3");
        Keyboard.Press(VirtualKeyShort.CONTROL);
        app.MouseClick("thr_2");
        app.MouseClick("thr_3");
        Keyboard.Release(VirtualKeyShort.CONTROL);
        AppDriver.Until("three rows chosen", () => new[] { "thr_1", "thr_2", "thr_3" }.All(id => app.Find(id).ItemStatus == "selected"));
        RightClick(app, "thr_2");
        Item(app, "Delete (3)…");
        AppDriver.Shot("chats-10-several-dark", app.Window);
        Item(app, "Add to Group").Click();
        Item(app, "New group…").Click();
        app.Find("fd.group.name").AsTextBox().Text = "Backend";
        AppDriver.Shot("chats-11-group-dialog-dark", app.Window);
        app.Click("fd.group.save");
        app.Find("fd.sidebar.group.Backend");
        Escape();
        app.MouseClick("thr_pin");
        foreach (var id in new[] { "thr_1", "thr_2", "thr_3" }) await Update(id, group: "");
        AppDriver.Until("the group gone", () => !app.Shows("fd.sidebar.group.Backend"));
        Note("three threads in a new group");

        // Rename in the row, with real keys.
        AppDriver.ToFront(app.Window);
        app.MouseClick("thr_3");
        app.Find("thr_3").Focus();
        AppDriver.Keys(VirtualKeyShort.F2);
        app.Find("fd.sidebar.rename");
        AppDriver.Shot("chats-12-rename-dark", app.Window);
        AppDriver.Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.KEY_A);
        Keyboard.Type("Quotas of the API");
        Keyboard.Type(VirtualKeyShort.ENTER);
        AppDriver.Until("the new title", () => app.Find("thr_3").Name == "Quotas of the API, api-server");

        // Delete asks first.
        RightClick(app, "thr_3");
        Item(app, "Delete…").Click();
        app.Text("Delete thread \"Quotas of the API\"?");
        AppDriver.Shot("chats-13-delete-dark", app.Window);
        Escape();
        app.Find("thr_3");

        // Move to another project.
        RightClick(app, "thr_3");
        Item(app, "Move to Project…").Click();
        app.Click("fd.move.prj_c_2");
        AppDriver.Shot("chats-14-move-dark", app.Window);
        app.Click("fd.move.confirm");
        AppDriver.Until("the thread in its new project", () => app.Find("thr_3").Name == "Quotas of the API, Fondation");
        Note("renamed and moved");
        RightClick(app, "thr_3");
        Item(app, "Continue on Another Machine…").Click();
        app.Find("fd.continue.dialog");
        AppDriver.Shot("chats-15-continue-dark", app.Window);
        Escape();
    }

    /// <summary>Presses on a row, moves in small steps to another place, releases: the drag of a user.</summary>
    private static void DragTo(AppDriver app, string from, Func<System.Drawing.Point> to, string? shot = null)
    {
        var start = app.Find(from).GetClickablePoint();
        AppDriver.MoveMouse(start);
        Mouse.Down(MouseButton.Left);
        for (var i = 1; i <= 8; i++) { AppDriver.MoveMouse(new System.Drawing.Point(start.X, start.Y + i * 3)); Thread.Sleep(40); }
        Thread.Sleep(500);
        var end = to();
        for (var i = 1; i <= 10; i++) { AppDriver.MoveMouse(new System.Drawing.Point(start.X + (end.X - start.X) * i / 10, start.Y + 24 + (end.Y - start.Y - 24) * i / 10)); Thread.Sleep(40); }
        AppDriver.MoveMouse(new System.Drawing.Point(end.X + 3, end.Y + 1));
        Thread.Sleep(500);
        if (shot is not null) using (var picture = FlaUI.Core.Capturing.Capture.Element(app.Window)) picture.ToFile(Path.Combine(Environment.GetEnvironmentVariable("FONDATION_UI_SHOTS") ?? Path.GetTempPath(), shot + ".png"));
        Mouse.Up(MouseButton.Left);
        Thread.Sleep(600);
    }

    private async Task Moves(AppDriver app)
    {
        AppDriver.ToFront(app.Window);
        // On the place "Pinned", which only shows during the drag.
        DragTo(app, "thr_3", () => app.Find("fd.sidebar.target:Pinned").GetClickablePoint(), "chats-16-drag-dark");
        AppDriver.Until("the thread pinned", () => app.Find("thr_3").BoundingRectangle.Top < app.Find("thr_1").BoundingRectangle.Top);
        var shell = await AppDriver.Api(HttpMethod.Get, "/api/shell");
        Assert.True(shell.GetProperty("active_threads").EnumerateArray().Single(t => t.GetProperty("id").GetString() == "thr_3").GetProperty("pinned").GetBoolean());
        Note("a drag pinned a thread");

        DragTo(app, "thr_3", () => app.Find("fd.sidebar.shelf.settled").GetClickablePoint());
        AppDriver.Until("the thread settled", () => !app.Shows("thr_3"));
        app.Click("fd.sidebar.shelf.settled");
        app.Find("thr_3");
        app.Click("fd.sidebar.shelf.snoozed");
        app.Find("thr_nap");
        AppDriver.Shot("chats-17-shelves-dark", app.Window);
        app.SetMode("Light");
        AppDriver.ToFront(app.Window);
        AppDriver.Shot("chats-18-shelves-light", app.Window);
        RightClick(app, "thr_1");
        AppDriver.Shot("chats-19-menu-light", app.Window);
        Escape();
        app.Click("fd.sidebar.shelf.settled");
        app.Click("fd.sidebar.shelf.snoozed");

        app.Click("fd.sidebar.scope");
        Pop(app, "fd.scope.search");
        AppDriver.Shot("chats-20-scope-light", app.Window);
        Pop(app, "fd.scope.prj_c_1").AsButton().Invoke();
        AppDriver.Until("one project", () => app.Shows("thr_1") && !app.Shows("thr_2"));
        AppDriver.Shot("chats-21-scoped-light", app.Window);
        app.Click("fd.sidebar.scope");
        Pop(app, "fd.scope.all").AsButton().Invoke();
        app.Find("thr_2");
        Note("shelves and scope");
    }

    private void Folders(AppDriver app)
    {
        app.OpenSettings("general");
        app.Find("fd.settings.group").AsToggleButton().Toggle();
        app.CloseSettings();
        app.Find("prj_c_1");
        AppDriver.Shot("chats-22-folders-light", app.Window);
        app.SetMode("Dark");
        AppDriver.Shot("chats-23-folders-dark", app.Window);
        app.Click("prj_c_1");
        AppDriver.Until("the folder closed", () => !app.Shows("thr_1") && app.Find("prj_c_1").ItemStatus == "Collapsed");
        app.Click("prj_c_1");
        app.OpenSettings("general");
        app.Find("fd.settings.group").AsToggleButton().Toggle();
        app.CloseSettings();
        Note("folders");
    }

    private void AddProject(AppDriver app)
    {
        AppDriver.ToFront(app.Window);
        app.Click("fd.sidebar.scope");
        Pop(app, "fd.scope.add").AsButton().Invoke();
        app.Find("fd.addProject.LocalFolder");
        AppDriver.Shot("chats-24-add-project-dark", app.Window);
        app.Click("fd.addProject.LocalFolder");
        AppDriver.Until("the folders", () => app.Window.FindFirstDescendant("fd.addProject.folder"));
        AppDriver.Shot("chats-25-add-folder-dark", app.Window);
        app.Find("fd.addProject.field").AsTextBox().Text = @"~\code\brand-new";
        AppDriver.Until("the words of the button", () => app.Find("fd.addProject.go").Name == "Create & Add (Enter)");
        app.Find("fd.addProject.field").Focus();
        Keyboard.Type(VirtualKeyShort.ENTER);
        AppDriver.Until("the dialog closed", () => !app.Shows("fd.addProject.field"));
        app.Click("fd.sidebar.scope");
        app.Text("brand-new");
        Pop(app, "fd.scope.add").AsButton().Invoke();
        app.Click("fd.addProject.NewProject");
        app.Find("fd.addProject.field").AsTextBox().Text = "from-a-name";
        app.Click("fd.addProject.go");
        AppDriver.Until("the last step", () => app.Find("fd.addProject.go").Name == "Create (Enter)");
        AppDriver.Shot("chats-26-add-place-dark", app.Window);
        Escape();
        AppDriver.Until("the dialog closed", () => !app.Shows("fd.addProject.field"));
        Note("a folder was made and added");
    }

    private void Layout(AppDriver app)
    {
        AppDriver.ToFront(app.Window);
        AppDriver.Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.SHIFT, VirtualKeyShort.F11);
        app.Find("fd.rowLayout.item.branch");
        AppDriver.Shot("chats-27-row-layout-dark", app.Window);
        // The keyboard moves an item from line to line.
        app.Find("fd.rowLayout.item.branch").Focus();
        AppDriver.Keys(VirtualKeyShort.UP);
        AppDriver.Until("Branch on the bottom line", () => app.Window.FindFirstDescendant("fd.rowLayout.bottom")?.FindFirstDescendant("fd.rowLayout.item.branch"));
        app.Find("fd.rowLayout.item.branch").AsButton().Invoke();
        Item(app, "Icon only");
        AppDriver.Shot("chats-28-row-layout-menu-dark", app.Window);
        Item(app, "Move to Top").Click();
        AppDriver.Until("Branch on the top line", () => app.Window.FindFirstDescendant("fd.rowLayout.top")?.FindFirstDescendant("fd.rowLayout.item.branch"));
        app.Click("fd.rowLayout.height.same");
        AppDriver.Until("the height", () => app.Window.FindFirstDescendant("fd.rowLayout.height.same")?.ItemStatus == "selected");
        AppDriver.Shot("chats-29-row-layout-changed-dark", app.Window);
        app.Click("fd.rowLayout.reset");
        AppDriver.Until("Branch hidden again", () => app.Window.FindFirstDescendant("fd.rowLayout.hidden")?.FindFirstDescendant("fd.rowLayout.item.branch"));
        app.Click("fd.rowLayout.done");
        AppDriver.Until("the sheet closed", () => !app.Shows("fd.rowLayout.done"));
        Note("the layout of the rows");
    }

    private void Icons(AppDriver app)
    {
        app.Click("thr_1");
        AppDriver.Until("the thread open", () => app.Find("thr_1").ItemStatus == "selected");
        AppDriver.Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.SHIFT, VirtualKeyShort.F9);
        app.Find("fd.projectIcon.search").AsTextBox().Text = "glo";
        AppDriver.Until("the globe", () => app.Find("fd.projectIcon").FindFirstDescendant(c => c.ByName("globe"))).AsButton().Invoke();
        app.Click("fd.projectIcon.color.teal");
        app.Find("fd.projectIcon.search").AsTextBox().Text = "";
        AppDriver.Shot("chats-30-project-icon-dark", app.Window);
        AppDriver.Until("the tab Emoji", () => app.Find("fd.projectIcon.type").FindFirstDescendant(c => c.ByName("Emoji"))).AsButton().Invoke();
        AppDriver.Until("the emoji", () => app.Find("fd.projectIcon").FindFirstDescendant(c => c.ByName("Rocket")));
        AppDriver.Shot("chats-31-project-emoji-dark", app.Window);
        AppDriver.Until("the tab Monogram", () => app.Find("fd.projectIcon.type").FindFirstDescendant(c => c.ByName("Monogram"))).AsButton().Invoke();
        app.Find("fd.projectIcon.letters").AsTextBox().Text = "W-";
        AppDriver.Until("no save of a dash", () => !app.Find("fd.projectIcon.save").IsEnabled);
        app.Find("fd.projectIcon.letters").AsTextBox().Text = "ws";
        AppDriver.Shot("chats-32-project-monogram-dark", app.Window);
        app.Click("fd.projectIcon.save");
        AppDriver.Until("the sheet closed", () => !app.Shows("fd.projectIcon.save"));
        AppDriver.Shot("chats-33-icons-dark", app.Window);
        // No click on the title bar here: the long title of the thread is under it, and opens its menu.
        app.SetMode("Light");
        AppDriver.Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.SHIFT, VirtualKeyShort.F9);
        app.Find("fd.projectIcon.letters");
        AppDriver.Shot("chats-34-project-icon-light", app.Window);
        Escape();
        AppDriver.Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.SHIFT, VirtualKeyShort.F11);
        app.Find("fd.rowLayout.item.branch");
        AppDriver.Shot("chats-35-row-layout-light", app.Window);
        Escape();
        Note("icons of projects");
    }
}
