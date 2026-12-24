using System.Text.Json.Nodes;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Definitions;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;

namespace Fondation.App.UiTests;

/// <summary>The repository of a thread: its changes, commits, a push with hooks, conflicts, the surfaces of the panel.</summary>
public sealed partial class GitUiTest
{
    [UiFact]
    public Task Changes_are_read_committed_and_pushed() => Run("changes", async app =>
    {
        app.Find("fd.diff.file.src/checkout.ts");
        Choose(app, "fd.diff.scope", "Uncommitted");
        app.Find("fd.diff.file.src/notes/new.ts");
        Both(app, "changes-01-stacked");
        app.Click("fd.panel.maximize");
        Thread.Sleep(800);
        Press(app, "fd.diff.tree");
        Press(app, "fd.diff.split");
        Thread.Sleep(600);
        AppDriver.Shot("changes-02-wide-dark", app.Window);
        Press(app, "fd.diff.tree.src/notes");
        Assert.Equal("collapsed", app.Find("fd.diff.tree.src/notes").ItemStatus);
        Press(app, "fd.diff.tree.all");
        Press(app, "fd.diff.stacked");
        Press(app, "fd.diff.wrap");
        Press(app, "fd.diff.spaces");
        Press(app, "fd.diff.options");
        AppDriver.Shot("changes-03-options-dark", app.Window);
        Escape();
        Choose(app, "fd.diff.options", "Hide test files");
        AppDriver.Until("the tests hidden", () => Gone(app, "fd.diff.file.tests/checkout.test.ts"));
        Says(app, "Show 1 hidden test file");
        AppDriver.Until("the button", () => app.Window.FindFirstDescendant(c => c.ByName("Show 1 hidden test file"))).AsButton().Invoke();
        Choose(app, "fd.diff.options", "Mark all as viewed");
        Says(app, "Viewed");
        Choose(app, "fd.diff.scope", "Changes");
        Press(app, "fd.diff.base");
        AppDriver.Shot("changes-04-base-dark", app.Window);
        Escape();
        Choose(app, "fd.diff.scope", "Latest turn");
        app.Find("fd.diff.placeholder");
        Choose(app, "fd.diff.scope", "Uncommitted");
        Note("scopes, tree, options");

        // A comment on a line goes to the message, and leaves it when it is deleted.
        app.Click("fd.panel.maximize");
        Press(app, "fd.diff.line.src/checkout.ts#0#1");
        Type(app, "fd.diff.comment", "Why here?");
        AppDriver.Shot("changes-05-comment-dark", app.Window);
        Press(app, "fd.diff.comment.send");
        AppDriver.Until("the comment in the message", () => app.Find("fd.composer.field").AsTextBox().Text.Contains("Why here?"));
        AppDriver.Until("Delete", () => app.Window.FindFirstDescendant(c => c.ByName("Delete comment"))).AsButton().Invoke();
        AppDriver.Until("the message without it", () => !app.Find("fd.composer.field").AsTextBox().Text.Contains("Why here?"));

        // The dialogs of the control.
        app.Click("fd.panel.hide");
        Press(app, "fd.git.menu");
        Thread.Sleep(400);
        AppDriver.Shot("git-01-menu-dark", app.Window);
        Escape();
        Choose(app, "fd.git.menu", "Commit");
        AppDriver.Until("the files", () => app.Find("fd.commit.count").Name == "3 of 3");
        AppDriver.Until("the test file", () => app.Window.FindFirstDescendant(c => c.ByName("Include tests/checkout.test.ts"))).Patterns.Toggle.Pattern.Toggle();
        AppDriver.Until("two files", () => app.Find("fd.commit.count").Name == "2 of 3");
        Type(app, "fd.commit.message", "Keep the address");
        AppDriver.Shot("git-02-commit-dark", app.Window);
        Press(app, "fd.commit.ok");
        AppDriver.Until("the dialog closed", () => Gone(app, "fd.commit"));
        Assert.Contains("Keep the address", Git(Shop, "log", "-1", "--format=%s"));
        Assert.Contains("tests/checkout.test.ts", Git(Shop, "status", "--short"));
        Choose(app, "fd.git.menu", "Push");
        AppDriver.Until("the push", () => Git(Shop, "status", "-sb").StartsWith("## fix-address...origin/fix-address\n", StringComparison.Ordinal), 40);
        Choose(app, "fd.git.menu", "Create PR");
        Assert.Equal("Fix Address", app.Find("fd.createPull.title").AsTextBox().Text);
        Type(app, "fd.createPull.body", "It was lost.");
        AppDriver.Shot("git-03-create-dark", app.Window);
        FakeGh.Set("fail", new JsonObject { ["pr create"] = "a pull request already exists" });
        Press(app, "fd.createPull.ok");
        AppDriver.Until("the refusal", () => app.Find("fd.git.error").Name.Contains("already exists"));
        FakeGh.Set("fail", null);
        AppDriver.Until("Cancel", () => app.Find("fd.createPull").FindFirstDescendant(c => c.ByName("Cancel"))).AsButton().Invoke();
        Choose(app, "fd.git.menu", "Link pull request to thread");
        Press(app, "fd.pickPull.103");
        AppDriver.Until("linked", () => app.Find("fd.pickPull.103").ItemStatus == "linked");
        AppDriver.Shot("git-04-link-dark", app.Window);
        AppDriver.Until("Done", () => app.Find("fd.pickPull").FindFirstDescendant(c => c.ByName("Done"))).AsButton().Invoke();
        Choose(app, "fd.git.menu", "Checkout pull request");
        Type(app, "fd.pickPull.field", "#103");
        AppDriver.Shot("git-05-checkout-dark", app.Window);
        Press(app, "fd.pickPull.ok");
        AppDriver.Until("checked out", () => Gone(app, "fd.pickPull"));
        Assert.Contains("pr checkout 103", FakeGh.Calls);
        Choose(app, "fd.git.menu", "Publish repository...");
        Press(app, "fd.publish.next");
        AppDriver.Shot("git-06-publish-dark", app.Window);
        Escape();
        Note("commit, push, create, link, check out, publish");

        // The two surfaces of the panel.
        app.MouseClick("fd.panel.show");
        app.Click("fd.panel.newTab");
        AppDriver.Until("the surface can open", () => app.Find("fd.panel.launcher.linked").IsEnabled);
        app.Click("fd.panel.launcher.linked");
        app.Find("fd.linked.pr.103");
        AppDriver.Shot("linked-01-dark", app.Window);
        Press(app, "fd.linked.link");
        Type(app, "fd.ask.field", "nope");
        Answer(app, "Link pull request", "Link");
        Says(app, "Use a pull request URL, 123, or #123.");
        AppDriver.Shot("linked-02-dialog-dark", app.Window);
        Answer(app, "Link pull request", "Cancel");
        app.Click("fd.panel.newTab");
        AppDriver.Until("the surface can open", () => app.Find("fd.panel.launcher.pr").IsEnabled);
        app.Click("fd.panel.launcher.pr");
        AppDriver.Until("the pull request of the branch", () => app.Find("fd.branchPull.title").Name.StartsWith("Checkout keeps", StringComparison.Ordinal));
        AppDriver.Shot("linked-03-branch-dark", app.Window);
        app.SetMode("Light");
        app.Click("fd.panel.tab.diff");
        AppDriver.Shot("changes-01-stacked-light", app.Window);
        app.Click("fd.panel.tab.linked");
        AppDriver.Shot("linked-01-light", app.Window);
        await Task.CompletedTask;
    });

    [UiFact]
    public Task A_push_waits_for_its_hooks_and_conflicts_are_resolved() => Run("conflicts", async app =>
    {
        // A hook nobody approved yet.
        Write(Shop, ".git/hooks/pre-push", "#!/bin/sh\nexit 0\n");
        Git(Shop, "add", ".");
        Git(Shop, "commit", "-m", "Both files");
        app.Find("fd.diff.file.src/checkout.ts");
        Choose(app, "fd.diff.options", "Push branch");
        app.Find("fd.diff.hooks");
        AppDriver.Shot("hooks-01-dark", app.Window);
        Press(app, "fd.diff.hooks.approve");
        AppDriver.Until("the push", () => Git(Shop, "status", "-sb").StartsWith("## fix-address...origin/fix-address\n", StringComparison.Ordinal), 40);
        AppDriver.Until("no hook any more", () => Gone(app, "fd.diff.hooks"));

        // main changed the same lines, and another file that the branch deleted.
        Git(Shop, "rm", "src/prices.ts");
        Git(Shop, "commit", "-m", "No prices");
        Git(Shop, "switch", "main");
        Write(Shop, "src/checkout.ts", "export async function submit(form) {\n  const result = await charge(form.card, 3);\n  if (!result.ok) {\n    form.clear();\n    return result.reason;\n  }\n  return null;\n}\n");
        Write(Shop, "src/prices.ts", "export const tax = 0.21;\n");
        Git(Shop, "commit", "-am", "Clear");
        Git(Shop, "switch", "fix-address");
        Git(Shop, "merge", "main");
        Choose(app, "fd.diff.scope", "Uncommitted");
        app.Find("fd.diff.conflicts");
        AppDriver.Shot("conflicts-01-banner-dark", app.Window);
        Press(app, "fd.diff.conflicts.open");
        app.Find("fd.conflicts.0.Ours");
        Both(app, "conflicts-02-window");
        Press(app, "fd.conflicts.base");
        Press(app, "fd.conflicts.0.Both");
        Press(app, "fd.conflicts.0.edit");
        AppDriver.Shot("conflicts-03-edit-dark", app.Window);
        Type(app, "fd.conflicts.0.custom", "  draft.save(form.address);\n  const result = await charge(form.card, 3);\n");
        for (var i = 1; !Gone(app, $"fd.conflicts.{i}.Ours"); i++) Press(app, $"fd.conflicts.{i}.Theirs");
        Press(app, "fd.conflicts.apply");
        AppDriver.Until("the next file", () => app.Find("fd.conflicts.file.src/prices.ts").ItemStatus == "selected");
        AppDriver.Shot("conflicts-04-deleted-dark", app.Window);
        Press(app, "fd.conflicts.theirs");
        AppDriver.Until("all resolved", () => app.Find("fd.conflicts.progress").Name == "Every file is resolved. Continue to finish.");
        AppDriver.Shot("conflicts-05-resolved-dark", app.Window);
        Press(app, "fd.conflicts.continue");
        AppDriver.Until("the window closed", () => Gone(app, "fd.conflicts"));
        Assert.Contains("charge(form.card, 3)", File.ReadAllText(Path.Combine(Shop, "src", "checkout.ts")));
        Assert.DoesNotContain("<<<<<<<", File.ReadAllText(Path.Combine(Shop, "src", "checkout.ts")));
        AppDriver.Until("no banner any more", () => Gone(app, "fd.diff.conflicts"));
        await Task.CompletedTask;
    });
}
