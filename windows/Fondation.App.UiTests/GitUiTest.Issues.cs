using System.Text.Json.Nodes;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Definitions;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;

namespace Fondation.App.UiTests;

/// <summary>The issues: the list, the page, the threads they start.</summary>
public sealed partial class GitUiTest
{
    [UiFact]
    public Task Issues_are_found_answered_and_closed() => Run("issues", async app =>
    {
        app.Click("fd.sidebar.activity");
        AppDriver.Until("the switch of the lists", () => app.Find("fd.list.kind").FindFirstDescendant(c => c.ByName("Issues"))).AsButton().Invoke();
        app.Find("fd.issues.row.prj_1#12");
        Both(app, "issues-01-list");
        Press(app, "fd.list.filters");
        AppDriver.Shot("issues-02-filters-dark", app.Window);
        Escape();
        Choose(app, "fd.list.filters", "Involvement   All", "Assigned to me");
        AppDriver.Until("mine only", () => Rows(app, "fd.issues.list") is ["fd.issues.row.prj_1#12"]);
        Choose(app, "fd.list.filters", "Clear filters");
        app.Find("fd.issues.row.prj_2#21");
        // The menu of a row: a right click.
        Mouse.Click(app.Find("fd.issues.row.prj_2#21").GetClickablePoint(), MouseButton.Right);
        AppDriver.Until("Hide", () => Desktop(app).FindFirstDescendant(c => c.ByName("Hide api-server"))).Patterns.Invoke.Pattern.Invoke();
        AppDriver.Until("the project hidden", () => Gone(app, "fd.issues.row.prj_2#21"));
        Type(app, "fd.issues.search", "zzz");
        app.Find("fd.list.empty");
        AppDriver.Shot("issues-03-nothing-dark", app.Window);
        Type(app, "fd.issues.search", "");

        app.Find("fd.issues.list").Focus();
        Keyboard.Type(VirtualKeyShort.DOWN);
        Thread.Sleep(300);
        Keyboard.Type(Enter);
        app.Find("fd.issue.content");
        Says(app, "Remark 32");
        Both(app, "issue-01-page");
        Press(app, "fd.issue.older");
        Says(app, "Remark 1");
        AppDriver.Until("no older ones", () => Gone(app, "fd.issue.older"));
        // The page stays where it was.
        Assert.True(app.Find("fd.issue.changeLabels").BoundingRectangle.Bottom > app.Find("fd.issue.content").BoundingRectangle.Top);
        Press(app, "fd.issue.changeLabels");
        Type(app, "fd.labels.field", "late");
        AppDriver.Until("the label", () => Any(app, "fd.labels.field").Parent.FindFirstDescendant(c => c.ByName("later").And(c.ByControlType(ControlType.CheckBox)))).Patterns.Toggle.Pattern.Toggle();
        AppDriver.Shot("issue-02-labels-dark", app.Window);
        Press(app, "fd.labels.ok");
        Banner(app, "Labels updated");
        Press(app, "fd.issue.changeAssignees");
        Type(app, "fd.people.field", "zo");
        AppDriver.Until("zoe", () => Any(app, "fd.people.field").Parent.FindFirstDescendant(c => c.ByName("zoe").And(c.ByControlType(ControlType.CheckBox)))).Patterns.Toggle.Pattern.Toggle();
        AppDriver.Shot("issue-03-people-dark", app.Window);
        Press(app, "fd.people.ok");
        Banner(app, "Assignees updated");
        Assert.Equal(["me", "zoe"], FakeGh.Item("issues", 12)["assignees"]!.AsArray().Select(a => a!["login"]!.GetValue<string>()));
        Press(app, "fd.issue.linkThis");
        AppDriver.Until("linked", () => app.Window.FindFirstDescendant(c => c.ByName("Unlink from thread, Keep the address of the form")));
        Press(app, "fd.issue.editTitle");
        Type(app, "fd.issue.title.field", "The address is lost");
        Press(app, "fd.issue.title.save");
        Banner(app, "Title updated");
        Press(app, "fd.issue.editBody");
        Type(app, "fd.issue.body.field", "Shorter.");
        Press(app, "fd.issue.body.save");
        Banner(app, "Description updated");
        Type(app, "fd.issue.composer", "Fixed.");
        Press(app, "fd.issue.closes");
        Press(app, "fd.issue.comment");
        Answer(app, "Comment and close #12?", "Comment and close");
        Banner(app, "Commented and closed #12");
        AppDriver.Until("the end of the issue", () => app.Window.FindFirstDescendant(c => c.ByName("closed this as Completed")));
        app.ScrollTo("fd.issue.content", 100);
        app.SetMode("Light");
        AppDriver.Shot("issue-04-closed-light", app.Window);
        app.ScrollTo("fd.issue.content", 0);
        AppDriver.Shot("issue-05-top-light", app.Window);
        Choose(app, "fd.issue.state", "Reopen…");
        Answer(app, "Reopen #12?", "Reopen");
        Banner(app, "Reopened #12");
        FakeGh.Set("fail", new JsonObject { ["issue edit"] = "HTTP 403: Must have triage rights" });
        Press(app, "fd.issue.editTitle");
        Type(app, "fd.issue.title.field", "Another");
        Press(app, "fd.issue.title.save");
        Banner(app, "forge CLI error: HTTP 403: Must have triage rights");
        FakeGh.Set("fail", null);
        Escape();
        Press(app, "fd.issue.start");
        AppDriver.Until("the thread that starts", () => app.Window.FindAllDescendants().Any(e => e.Properties.Name.ValueOrDefault?.Contains("You asked: Fix issue #12 (https://github.com/acme/web-shop/issues/12): The address is lost") == true));
        AppDriver.Shot("issue-06-thread-light", app.Window);
        await Task.CompletedTask;
    });

    [UiFact]
    public Task The_map_of_the_machines_links_several() => Run("map", async app =>
    {
        for (var i = 0; i < 10; i++)
        {
            await AppDriver.Api(HttpMethod.Post, "/api/peers", new { environment_id = $"env_{i}", name = $"Machine {i}", endpoint = $"http://127.0.0.1:{9100 + i}", host_pubkey_b64 = "AAAA", status = i == 0 ? "connected" : i % 2 == 0 ? "paired" : "offline", linked_at_ms = 1L });
        }
        OpenMap(app);
        app.Reach("fd.linkMap.cluster");
        Type(app, "fd.linkMap.find", "Machine 9");
        AppDriver.Shot("map-05-find-dark", app.Window);
        Type(app, "fd.linkMap.find", "");
        Press(app, "fd.linkMap.zoomOut");
        Press(app, "fd.linkMap.zoomFit");
        Says(app, "11 machines, 10 links");
        Thread.Sleep(1500);
        AppDriver.Shot("map-01-folded-dark", app.Window);
        Press(app, "fd.linkMap.node.env_9");
        app.Reach("fd.linkMap.details");
        app.Find("fd.linkMap").Focus();
        Keyboard.Type(VirtualKeyShort.SPACE);
        Keyboard.Type(VirtualKeyShort.DOWN);
        Keyboard.Type(VirtualKeyShort.SPACE);
        AppDriver.Until("two picked", () => app.Reach("fd.linkMap.picked").Name == "Link 2 machines…");
        AppDriver.Shot("map-02-details-dark", app.Window);
        Press(app, "fd.linkMap.cluster");
        AppDriver.Until("all of them", () => !Gone(app, "fd.linkMap.node.env_0"));
        Press(app, "fd.linkMap.picked");
        app.Find("fd.linkSheet");
        Thread.Sleep(500);
        AppDriver.Shot("map-03-sheet-dark", app.Window);
        Press(app, "fd.linkSheet.ok");
        AppDriver.Until("the end of the run", () => app.Window.FindFirstDescendant("fd.linkSheet.summary") is { } s && s.Name.StartsWith("Linked 2 machines.", StringComparison.Ordinal), 90);
        AppDriver.Shot("map-04-done-dark", app.Window);
        Press(app, "fd.linkSheet.close");
        // The map reads the machines again, and their places change.
        Thread.Sleep(2500);
        // The handle of a machine, dropped on another one.
        app.Reach("fd.linkMap.find");
        var (from, to) = (app.Find("fd.linkMap.link.env_9").GetClickablePoint(), app.Find("fd.linkMap.node.env_7").GetClickablePoint());
        AppDriver.DragTo(from, to);
        AppDriver.Until("the sheet for one", () => app.Window.FindFirstDescendant("fd.linkSheet")?.Name == "Link Machine 9 to Machine 7");
        Press(app, "fd.linkSheet.close");
        Press(app, "fd.linkMap.node.env_0");
        var forget = AppDriver.Until("Forget", () => app.Window.FindFirstDescendant(c => c.ByName("Forget")));
        forget.AsButton().Invoke();
        AppDriver.Until("one less", () => Gone(app, "fd.linkMap.node.env_0"));
        app.CloseSettings();
        app.SetMode("Light");
        OpenMap(app);
        app.Reach("fd.linkMap.cluster");
        Thread.Sleep(1200);
        AppDriver.Shot("map-01-folded-light", app.Window);
        app.CloseSettings();
    });

    /// <summary>The map is on the page Computers, one of the pages of Account.</summary>
    private static void OpenMap(AppDriver app)
    {
        app.OpenSettings("account");
        app.Reach("fd.linkMap.find");
        Thread.Sleep(600);
    }

    /// <summary>The settings of Windows for the eyes: text at 150 %, then a contrast theme.</summary>
    [UiFact]
    public async Task Large_text_and_a_contrast_theme()
    {
        using var key = Microsoft.Win32.Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Accessibility");
        key.SetValue("TextScaleFactor", 150, Microsoft.Win32.RegistryValueKind.DWord);
        try { await Run("sight", app => Eyes(app, key)); }
        finally { key.DeleteValue("TextScaleFactor", false); }
    }

    private static async Task Eyes(AppDriver app, Microsoft.Win32.RegistryKey key)
    {
        void Look(string name)
        {
            app.Click("fd.pulls.row.prj_1#101");
            app.Find("fd.pull.mergeability");
            AppDriver.Shot(name + "-pull", app.Window);
            Press(app, "fd.pull.tab.code");
            Says(app, "Conversation on src/checkout.ts line 4");
            AppDriver.Shot(name + "-code", app.Window);
            Press(app, "fd.crumb.back");
            app.Find("fd.pulls.row.prj_1#102");
            AppDriver.Shot(name + "-list", app.Window);
        }
        try
        {
            app.Click("fd.sidebar.activity");
            app.Find("fd.pulls.row.prj_1#101");
            // The size of the text is read when the app starts.
            Look("sight-large");
            key.DeleteValue("TextScaleFactor");
            SightUiTest.Contrast(true);
            await Task.Delay(2500);
            Look("sight-contrast");
            OpenMap(app);
                AppDriver.Shot("sight-contrast-map", app.Window);
            app.CloseSettings();
        }
        finally
        {
            key.DeleteValue("TextScaleFactor", false);
            SightUiTest.Contrast(false);
        }
    }
}
