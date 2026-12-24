using System.Diagnostics;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;
using Xunit.Abstractions;

namespace Fondation.App.UiTests;

/// <summary>
/// The conversation on a real daemon: every type of item, the end that is followed, the jumps, the selection over
/// several messages, a reply being written, and a thread of 5000 items. Pictures in light and dark.
/// </summary>
public sealed class ThreadUiTest(ITestOutputHelper output)
{
    private const string Rich = "thr_rich", Long = "thr_long", Talk = "thr_talk", Fork = "thr_fork", Agent = "thr_agent", Agent2 = "thr_agent2", Text = "thr_text", Html = "thr_html", More = "thr_more";
    private static readonly string Folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "web-shop");

    private void Note(string text) => output.WriteLine($"{DateTime.Now:HH:mm:ss} {text}");

    private static object Turn(string thread, string run, string text) => new
    {
        type = "send_turn", thread_id = thread, run_id = run, text, attachments = Array.Empty<object>(), model_id = (string?)null, provider_instance_id = (string?)null, runtime_mode = (string?)null,
        interaction_mode = (string?)null,
    };

    /// <summary>A first run makes the project and the threads; the items go in while no daemon runs.</summary>
    private static async Task PrepareAsync(int items)
    {
        // The scripted agent of the daemon: a reply without any account.
        Environment.SetEnvironmentVariable("FONDATION_ENABLE_REPLAY", "1");
        AppDriver.Patience = 15;
        Environment.SetEnvironmentVariable("FONDATION_TIMELINE_PERF", Long);
        AppDriver.StartFresh();
        Directory.CreateDirectory(Path.Combine(Folder, "docs"));
        File.WriteAllBytes(Path.Combine(Folder, "docs", "cart.png"), Picture.Png(640, 400));
        Directory.CreateDirectory(Path.Combine(Folder, ".claude", "skills", "release"));
        File.WriteAllText(Path.Combine(Folder, ".claude", "skills", "release", "SKILL.md"), "---\nname: release\ndescription: Prepares a release of the shop.\n---\n\nWrite the notes first.\n");
        using (var app = new AppDriver())
        {
            AppDriver.Until("the daemon the app starts", () => File.Exists(Path.Combine(AppDriver.Home, "data", "daemon.json")), 90);
            app.Text("No projects yet");
            await AppDriver.Dispatch(new { type = "create_project", project_id = "prj_shop", name = "web-shop", root_path = Folder });
            foreach (var (id, title) in new[] { (Long, "Five thousand items"), (Talk, "A reply being written"), (Text, "Words of the reply"), (Html, "A page in the thread"), (More, "Rows seen less often"), (Rich, "Panier vidé à la connexion") }) await AppDriver.CreateThread(id, "prj_shop", title, "replay");
            foreach (var (id, title, origin) in new[] { (Fork, "Fork of the cart", "fork"), (Agent, "[explorer] Map the checkout flow", "subagent"), (Agent2, "[tester] Run the suite", "subagent") })
            {
                await AppDriver.Dispatch(new
                {
                    type = "create_thread", thread_id = id, project_id = "prj_shop", title, provider_instance_id = "replay", model_id = (string?)null, runtime_mode = "auto", interaction_mode = "default",
                    use_worktree = false, base_branch = (string?)null, parent_thread_id = Rich, link_origin = origin,
                });
            }
            app.Quit();
        }
        AppDriver.Until("the end of the daemon", () => Process.GetProcessesByName("fondationd").Length + Process.GetProcessesByName("fondationd-launcher").Length == 0, 15);
        using var seed = new Seed(AppDriver.Data);
        SeedRich(seed);
        SeedText(seed);
        SeedMore(seed);
        seed.Add(Html, "r1", 1_000, new { type = "user_message", text = "Draw the sales.", attachments = Array.Empty<object>(), is_steer = false });
        seed.Add(Html, "r1", 2_000, new { type = "html_visual", title = "Sales", html = "<body style='margin:0;font:16px Segoe UI;background:#1b2a41;color:#fff;display:grid;place-items:center;height:100vh'>A page of the agent</body>", height_px = 140 });
        seed.Add(Html, "r1", 3_000, new { type = "dynamic_tool", name = "show_board", summary = "", status = "completed", server = "linear", app_html = "<body style='font:14px Segoe UI'><button onclick=\"window.parent.postMessage({jsonrpc:'2.0',id:1,method:'ui/open-link',params:{url:'https://example.com'}},'*')\">Open</button></body>" });
        SeedLong(seed, items);
        seed.Add(Agent, "ra", 1_000, new { type = "user_message", text = "Map the checkout flow.", attachments = Array.Empty<object>(), is_steer = false });
        seed.Add(Agent, "ra", 2_000, new { type = "assistant_message", text = "The flow has **three** steps:\n\n1. cart\n2. address\n3. payment", streaming = false });
    }

    private static void SeedLong(Seed seed, int items)
    {
        var at = DateTimeOffset.UtcNow.AddDays(-2).ToUnixTimeMilliseconds();
        var words = "the parser drops the last token of the line when it ends without a break so the test that reads the cart after a login fails ".Split(' ');
        string Lines(int seedOf, int count) => string.Join(' ', Enumerable.Range(0, count).Select(i => words[(seedOf * 7 + i * 3) % words.Length]));
        for (var k = 0; k < items; k++)
        {
            at += 9_000;
            var run = $"run_l_{k / 5}";
            seed.Add(Long, run, at, (k % 5) switch
            {
                0 => new { type = "user_message", text = $"Question {k}: {Lines(k, 6 + k % 40)}?", attachments = Array.Empty<object>(), is_steer = false },
                1 => new { type = "command_execution", command_id = $"c{k}", command = $"cargo test --package shop -- case_{k}", cwd = (string?)null, exit_code = k % 35 == 1 ? 1 : 0, duration_ms = 640 + k },
                2 => new { type = "file_change", path = $"src/cart/part_{k % 90}.ts", added = 3 + k % 20, removed = k % 7, status = "completed" },
                3 => new { type = "reasoning", text = Lines(k, 20), duration_ms = 900, collapsed = true },
                _ => (object)new
                {
                    type = "assistant_message", streaming = false,
                    text = $"Reply {k}. {Lines(k, 20 + k % 90)}.\n\n- {Lines(k + 1, 8)}\n- {Lines(k + 2, 12)}\n\n{(k % 3 == 0 ? $"```ts\nconst a{k} = read(cart);\nassert(a{k}.length > 0);\n```\n\n" : "")}{Lines(k + 3, 30)} with `code_{k}` in it.",
                },
            });
        }
    }

    private static void SeedText(Seed seed)
    {
        var at = DateTimeOffset.UtcNow.AddMinutes(-30).ToUnixTimeMilliseconds();
        seed.Add(Text, "r1", at, new { type = "user_message", text = "Show me every block.", attachments = Array.Empty<object>(), is_steer = false });
        seed.Add(Text, "r1", at + 5_000, new
        {
            type = "assistant_message", streaming = false,
            text = """
            # The cart, read again

            The **session** changes at login, and the *old cart* stays under the ~~first~~ previous id. See `CartStore.merge` and [the docs](https://example.com/cart), or [src/cart/store.ts](src/cart/store.ts).

            ## What to do

            - Merge the two carts
            - Keep the quantity
              - the larger one wins
            - [x] Write the test
            - [ ] Run it on Safari

            1. Read the cookie
            2. Load both carts
            3. Save one

            > The order of the lines does not matter.
            >> A nested remark.

            ```ts
            export function merge(a: Cart, b: Cart): Cart {
              const lines = new Map(a.lines.map(l => [l.sku, l]));
              for (const l of b.lines) lines.set(l.sku, larger(lines.get(l.sku), l));
              return { ...a, lines: [...lines.values()] };
            }
            ```

            | Browser | Passed | Time |
            | --- | ---: | :---: |
            | Edge | 42 | 1.2 s |
            | Firefox | 41 | 1.9 s |
            | Safari with a much longer name that must wrap | 7 | `n/a` |

            $$ \frac{a+b}{2} \geq \sqrt{ab} $$

            ```mermaid
            graph LR
            A[Login] --> B{Cart?}
            B -->|yes| C(Merge)
            B -.-> D((New))
            C --> D
            ```

            ![The cart after the merge](docs/cart.png)

            ![A picture that is gone](docs/gone.png)

            ```bash
            npm test -- --grep cart
            ```

            ::artifact-template{artifact_kind=document display_name="Release note" skill_directory=C:\skills\note skill_name=artifact-template-note}
            """.ReplaceLineEndings("\r\n"),
        }, "itm_blocks");
    }

    private static void SeedRich(Seed seed)
    {
        var at = DateTimeOffset.UtcNow.AddMinutes(-20).ToUnixTimeMilliseconds();
        long Next(int seconds = 4) => at += seconds * 1000;
        seed.Add(Rich, "r1", Next(), new { type = "user_message", text = "The cart is empty after signing in. Find why, and keep the lines of the visitor.", attachments = Array.Empty<object>(), is_steer = false }, "itm_first");
        seed.Add(Rich, "r1", Next(), new { type = "reasoning", text = "The session id changes at login.\nThe cart is stored under the first one.", duration_ms = 1200, collapsed = true });
        seed.Add(Rich, "r1", Next(), new { type = "command_execution", command_id = "cmd_1", command = "npm test -- --grep cart", cwd = Folder, exit_code = 1, duration_ms = 2410 });
        seed.Add(Rich, "r1", Next(), new { type = "file_search", query = "mergeCart", matches = 4 });
        seed.Add(Rich, "r1", Next(), new { type = "web_search", query = "session fixation cart merge", results = 6 });
        seed.Add(Rich, "r1", Next(), new { type = "file_change", path = "src/cart/store.ts", added = 18, removed = 3, status = "completed" });
        seed.Add(Rich, "r1", Next(), new { type = "dynamic_tool", name = "preview_status", summary = "ready", status = "completed" });
        seed.Add(Rich, "r1", Next(), new
        {
            type = "todo_list",
            items = new object[] { new { title = "Find where the cart is lost", status = "completed" }, new { title = "Merge both carts", status = "in_progress" }, new { title = "Write the test", status = "pending" } },
        });
        seed.Add(Rich, "r1", Next(), new { type = "checkpoint", checkpoint_id = "ck_1", git_ref = "refs/fondation/ck_1", added = 18, removed = 3 });
        seed.Add(Rich, "r1", Next(), new { type = "assistant_message", text = "The cart is saved under the id of the **visitor**. I merge it with the one of the account at login.\n\nTwo files changed: `store.ts` and `login.ts`.", streaming = false }, "itm_reply");
        seed.Add(Rich, "r2", Next(60), new { type = "user_message", text = "And on Safari?", attachments = new object[] { new { hash_blake3 = "00", filename = "report.pdf", mime = "application/pdf", size_bytes = 1_200_000 } }, is_steer = false });
        seed.Add(Rich, "r2", Next(), new { type = "subagent", subagent_id = "a1", role = "explorer", child_thread_id = Agent, status = "completed", title = "[explorer] Map the checkout flow", started_at_ms = at, ended_at_ms = at + 64_000 });
        seed.Add(Rich, "r2", Next(), new { type = "subagent_report", child_thread_id = Agent, title = "Map the checkout flow", outcome = "completed", summary = "The flow has **three** steps: `cart`, `address` and `payment`." });
        seed.Add(Rich, "r2", Next(), new { type = "compaction", tokens_before = 182_340, tokens_after = 24_100, background_fork = false });
        seed.Add(Rich, "r2", Next(), new { type = "handoff", from_provider = "claude", to_provider = "codex", summary = "", from_model = "claude-opus-4", to_model = "gpt-5" });
        seed.Add(Rich, "r2", Next(), new { type = "created_thread", target_thread_id = Agent2, title = "Run the suite", side_chat = false });
        seed.Add(Rich, "r2", Next(), new { type = "fork", source_thread_id = Rich, source_ordinal = 10, target_thread_id = Fork });
        seed.Add(Rich, "r2", Next(), new { type = "system_notice", level = "warning", message = "The model was busy.\nThe turn went on after 12 s." });
        seed.Add(Rich, "r2", Next(), new
        {
            type = "workflow_opening",
            workflow = new
            {
                title = "Release check", description = "Three agents read the change", agents = "3 agents", script = string.Join('\n', Enumerable.Range(1, 20).Select(i => $"await agent('step {i}')")),
                phases = new object[]
                {
                    new
                    {
                        title = "Review",
                        members = new object[]
                        {
                            new { id = "m1", title = "Read the diff", status = "completed", progress = "No problem found", child_thread_id = Agent }, new { id = "m2", title = "Run the suite", status = "running", progress = "`npm test`", child_thread_id = Agent2 },
                            new { id = "m3", title = "Check the types", status = "failed", progress = "2 errors", child_thread_id = (string?)null },
                        },
                    },
                },
                unphased_members = Array.Empty<object>(),
            },
        });
        seed.Add(Rich, "r2", Next(), new { type = "system_notice", level = "mcp_sign_in", message = "linear" });
        seed.Add(Rich, "r2", Next(), new { type = "link_request", request_id = "lk_1", hint = "The build machine has the certificates.", approved = (bool?)null });
        seed.Add(Rich, "r2", Next(), new
        {
            type = "handoff_request", request_id = "ho_1", target_env_id = "env_2", status = "pending",
            candidates = new object[] { new { environment_id = "env_2", label = "Studio", linked = false, has_project = true, can_clone = false }, new { environment_id = "env_3", label = "Laptop", linked = true, has_project = true, can_clone = false } },
        });
        seed.Add(Rich, "r2", Next(), new { type = "assistant_message", text = "Safari keeps the cookie of the visitor for a day, so the merge works there too.", streaming = false });
        seed.Add(Rich, "r3", Next(90), new { type = "user_message", text = "Go on with the other browsers.", attachments = Array.Empty<object>(), is_steer = false });
        seed.Add(Rich, "r3", Next(), new { type = "error", code = "overloaded", message = "The provider is overloaded. Try again in a moment.", provider_instance_id = "replay" }, "itm_error");
    }

    /// <summary>Who sent a message, a skill, a run that was stopped, a new session, a page of text too long to draw, a failure with its details.</summary>
    private static void SeedMore(Seed seed)
    {
        var at = 1_000L;
        long Next() => at += 1_000;
        object Said(string text, object? sender) => new { type = "user_message", text, attachments = Array.Empty<object>(), is_steer = false, sender };
        seed.Add(More, "m1", Next(), Said("Use $release and tell me what is missing.", null));
        seed.Add(More, "m1", Next(), new { type = "run_interrupt_result", settled = true });
        seed.Add(More, "m2", Next(), Said("The notes are ready.", new { attribution = "agent", label = "Run the suite", thread_id = Agent2 }));
        seed.Add(More, "m2", Next(), new { type = "assistant_message", text = "```markdown\n# Notes\n\n- One **cart**\n```", streaming = false });
        seed.Add(More, "m3", Next(), Said("Check the prices.", new { attribution = "automation", label = "Every morning", task_id = "task_1" }));
        seed.Add(More, "m3", Next(), new { type = "assistant_message", text = string.Concat(Enumerable.Range(1, 6000).Select(i => $"Line {i} of a text that is far too long. ")), streaming = false });
        seed.Add(More, "m4", Next(), new { type = "system_notice", level = "fresh_session", message = "" });
        seed.Add(More, "m4", Next(), Said("Go on.", new { attribution = "app" }));
        seed.Add(More, "m4", Next(), new { type = "error", code = "provider", message = "The provider stopped.", detail = "exit code 3\nlast line of the program", provider_instance_id = "replay" });
    }

    private void Guard(AppDriver app, Action run)
    {
        try { run(); }
        catch
        {
            AppDriver.Shot("failure", app.Window);
            KeepLog();
            Tree(app);
            throw;
        }
    }

    /// <summary>What a screen reader finds in the conversation.</summary>
    private void Tree(AppDriver app)
    {
        foreach (var e in app.Window.FindAllDescendants())
        {
            try { output.WriteLine($"  {e.Properties.ControlType.ValueOrDefault} id={e.Properties.AutomationId.ValueOrDefault} name={e.Properties.Name.ValueOrDefault?.ReplaceLineEndings("|")} off={e.Properties.IsOffscreen.ValueOrDefault}"); }
            catch (System.Runtime.InteropServices.COMException) { }
        }
    }

    /// <summary>A button by the words a screen reader says.</summary>
    private static void Press(AppDriver app, string name) => AppDriver.Until(name, () => app.Window.FindFirstDescendant(c => c.ByName(name).And(c.ByControlType(FlaUI.Core.Definitions.ControlType.Button)))).AsButton().Invoke();

    [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "SystemParametersInfoW")]
    private static extern bool AnimationInfo(uint action, uint size, out int on, uint flags);

    [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "SystemParametersInfoW")]
    private static extern bool SetAnimation(uint action, uint size, nint on, uint flags);

    private static string Log => Path.Combine(AppDriver.Home, "app", "app.log");

    private static string[] ReadLog()
    {
        if (!File.Exists(Log)) return [];
        using var file = new FileStream(Log, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
        return new StreamReader(file).ReadToEnd().Split('\n', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);
    }

    private static void KeepLog() => File.WriteAllLines(Path.Combine(Environment.GetEnvironmentVariable("FONDATION_UI_SHOTS") ?? Path.GetTempPath(), "app.log.png"), ReadLog());

    [UiFact]
    public async Task Every_item_shows_and_the_reader_finds_a_way()
    {
        await PrepareAsync(60);
        using var app = new AppDriver();
        app.Window.Patterns.Window.Pattern.SetWindowVisualState(FlaUI.Core.Definitions.WindowVisualState.Maximized);
        Guard(app, () =>
        {
            app.Click(Rich);
            app.MouseClick("fd.panel.hide");
            app.Find("timeline-failure-row");
            Note("the thread opens at its end, on the turn that failed");
            Thread.Sleep(1500);
            foreach (var mode in new[] { "Light", "Dark" })
            {
                app.SetMode(mode);
                AppDriver.Shot($"thread-end-{mode.ToLowerInvariant()}", app.Window);
                foreach (var (part, name) in new[] { (66.0, "middle"), (33, "upper"), (0, "top") })
                {
                    app.ScrollTo("fd.thread.scroll", part);
                    Thread.Sleep(700);
                    AppDriver.Shot($"thread-{name}-{mode.ToLowerInvariant()}", app.Window);
                }
                app.ScrollTo("fd.thread.scroll", 100);
                Thread.Sleep(700);
            }
            app.ScrollTo("fd.thread.scroll", 0);
            app.Find("fd.thread.toEnd");
            foreach (var fold in app.Window.FindAllDescendants(c => c.ByAutomationId("fd.thread.fold"))) if (!fold.IsOffscreen) fold.AsButton().Invoke();
            Thread.Sleep(600);
            AppDriver.Shot("thread-fold-dark", app.Window);

            // Find, by keyboard: the count, the next, the way out.
            AppDriver.ToFront(app.Window);
            AppDriver.Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.KEY_F);
            app.Find("fd.find.field");
            Keyboard.Type("safari");
            AppDriver.Until("two matches", () => app.Find("fd.find.counter").Name == "1/2");
            Keyboard.Type(VirtualKeyShort.ENTER);
            AppDriver.Until("the second match", () => app.Find("fd.find.counter").Name == "2/2");
            AppDriver.Shot("thread-find-dark", app.Window);
            Keyboard.Type(VirtualKeyShort.ESCAPE);
            AppDriver.Until("the find bar closed", () => !app.Shows("fd.find.field"));

            Thread.Sleep(600);
            app.ScrollTo("fd.thread.scroll", 0);
            app.Click("fd.thread.toEnd");
            AppDriver.Until("the end", () => app.Shows("timeline-failure-row"));
            Note("find, scroll to end");

            // The title renames.
            app.Find("fd.thread.title").DoubleClick();
            Keyboard.Type("Cart lost at login");
            Keyboard.Type(VirtualKeyShort.ENTER);
            AppDriver.Until("the new title", () => app.Find("fd.thread.title").Name == "Cart lost at login");
            Note("the title was renamed in place");

            // The advanced interface: the tools with their details, the figures beside the fold.
            app.OpenSettings("general");
            AppDriver.Until("the switch of the advanced interface", () => app.Window.FindFirstDescendant("fd.settings.advanced")).AsToggleButton().Toggle();
            app.CloseSettings();
            app.Find("fd.thread.scroll");
            Thread.Sleep(1200);
            foreach (var (part, name) in new[] { (100.0, "end"), (45, "middle"), (0, "top") })
            {
                app.ScrollTo("fd.thread.scroll", part);
                Thread.Sleep(700);
                AppDriver.Shot($"thread-advanced-{name}", app.Window);
            }
        });
        app.Quit();
    }

    [UiFact]
    public async Task Sheets_panels_and_menus_open()
    {
        await PrepareAsync(60);
        using var app = new AppDriver();
        app.Window.Patterns.Window.Pattern.SetWindowVisualState(FlaUI.Core.Definitions.WindowVisualState.Maximized);
        Guard(app, () =>
        {
            // The sub-agent of the thread opens in the panel, read only.
            app.Click(Rich);
            app.Find("timeline-failure-row");
            Thread.Sleep(1000);
            app.ScrollTo("fd.thread.scroll", 25);
            Thread.Sleep(600);
            app.Click("fd.thread.subagent");
            app.Find("fd.agents.back");
            app.Text("cart");
            AppDriver.Shot("agents-one", app.Window);
            app.Click("fd.agents.back");
            app.Find("fd.agent." + Agent);
            AppDriver.Shot("agents-list", app.Window);
            app.MouseClick("fd.panel.hide");
            Note("sub-agents");

            // The actions of a message show under the pointer; its menu and "Edit from here".
            app.ScrollTo("fd.thread.scroll", 0);
            Thread.Sleep(500);
            var bubble = app.Find("fd.message.user").BoundingRectangle;
            AppDriver.MoveMouse(new(bubble.Right - 60, bubble.Top + 20));
            Thread.Sleep(400);
            AppDriver.ShotHere("message-hover", app.Window);
            Mouse.Click(new(bubble.Right - 200, bubble.Bottom - 6), MouseButton.Right);
            Thread.Sleep(500);
            AppDriver.ShotHere("message-menu", app.Window);
            Keyboard.Type(VirtualKeyShort.ESCAPE);
            Thread.Sleep(300);
            Press(app, "Edit from here");
            app.Text("Edit from here?");
            AppDriver.Shot("message-edit", app.Window);
            Keyboard.Type(VirtualKeyShort.ESCAPE);
            var rail = app.Find("fd.thread.minimap").BoundingRectangle;
            AppDriver.MoveMouse(new(rail.Left + 8, rail.Top + rail.Height / 2 + 4));
            Thread.Sleep(500);
            AppDriver.ShotHere("minimap-hover", app.Window);
            Note("actions, menu, minimap");

            // The diagram and the picture, alone.
            app.Click(Text);
            Thread.Sleep(1200);
            Press(app, "Expand diagram");
            Thread.Sleep(600);
            AppDriver.Shot("diagram", app.Window);
            Keyboard.Type(VirtualKeyShort.ESCAPE);
            Thread.Sleep(400);
            Press(app, "The cart after the merge, zoomable image");
            Thread.Sleep(1200);
            Press(app, "Draw on image");
            Thread.Sleep(400);
            var stage = app.Window.BoundingRectangle;
            Keyboard.Type("a");
            AppDriver.DragTo(new(stage.Left + stage.Width / 2 - 200, stage.Top + 500), new(stage.Left + stage.Width / 2 + 60, stage.Top + 320));
            AppDriver.Shot("viewer-drawing", app.Window);
            Press(app, "Done");
            Thread.Sleep(1000);
            AppDriver.Shot("viewer-done", app.Window);
            Keyboard.Type(VirtualKeyShort.ESCAPE);
            Note("diagram, picture, drawing");

            // A fork, with the way back to its source.
            app.Click(Fork);
            app.Find("fd.thread.parent");
            app.Find("fd.thread.merge");
            AppDriver.Shot("fork", app.Window);

            // Last: a web view hides from this test what comes after it.
            app.Click(Html);
            Thread.Sleep(4000);
            AppDriver.Shot("html", app.Window);
        });
    }

    [UiFact]
    public async Task The_thread_holds_with_a_contrast_theme_and_with_large_text()
    {
        await PrepareAsync(60);
        SightUiTest.Each((app, name) =>
        {
            app.Window.Patterns.Window.Pattern.SetWindowVisualState(FlaUI.Core.Definitions.WindowVisualState.Maximized);
            Guard(app, () =>
            {
                app.Click(Rich);
                app.MouseClick("fd.panel.hide");
                app.Find("timeline-failure-row");
                Thread.Sleep(1500);
                AppDriver.Shot($"thread-end-{name}", app.Window);
                foreach (var (part, where) in new[] { (50.0, "middle"), (0, "top") })
                {
                    app.ScrollTo("fd.thread.scroll", part);
                    Thread.Sleep(700);
                    AppDriver.Shot($"thread-{where}-{name}", app.Window);
                }
                app.Click(Text);
                Thread.Sleep(1200);
                AppDriver.Shot($"markdown-{name}", app.Window);
            });
        });
    }

    [UiFact]
    public async Task The_rows_seen_less_often_show()
    {
        // A remote session has no animations: on for this test.
        AnimationInfo(0x1042, 0, out var animated, 0);
        SetAnimation(0x1043, 0, 1, 2);
        await PrepareAsync(60);
        using var app = new AppDriver();
        app.Window.Patterns.Window.Pattern.SetWindowVisualState(FlaUI.Core.Definitions.WindowVisualState.Maximized);
        Guard(app, () =>
        {
            app.Click(More);
            app.MouseClick("fd.panel.hide");
            app.Find("timeline-failure-row");
            Press(app, "Show details");
            Thread.Sleep(800);
            app.ScrollTo("fd.thread.scroll", 100);
            Thread.Sleep(500);
            AppDriver.Shot("more-end", app.Window);
            foreach (var (part, name) in new[] { (50.0, "middle"), (0, "top") })
            {
                app.ScrollTo("fd.thread.scroll", part);
                Thread.Sleep(900);
                AppDriver.Shot("more-" + name, app.Window);
            }
            Assert.True(app.Find("fd.thread.scroll").Patterns.Scroll.Pattern.VerticalScrollPercent.Value < 0.1, "the top stays the top once its rows are made");
            // From the home to a thread, one composer travels.
            app.Click("fd.sidebar.newThread");
            Thread.Sleep(900);
            AppDriver.Shot("travel-home", app.Window);
            var high = app.Find("fd.composer.field").BoundingRectangle.Top;
            Assert.False(app.Shows("fd.thread.toEnd"), "the home has no end to scroll to");
            // UI Automation is too slow for 340 ms: pictures, taken beside the click.
            var frames = new List<(long At, FlaUI.Core.Capturing.CaptureImage Picture)>();
            var area = app.Window.BoundingRectangle;
            var clock = Stopwatch.StartNew();
            var filming = Task.Run(() => { while (clock.ElapsedMilliseconds < 2500) { frames.Add((clock.ElapsedMilliseconds, FlaUI.Core.Capturing.Capture.Rectangle(area))); Thread.Sleep(25); } });
            app.Click(More);
            filming.Wait();
            var low = app.Find("fd.composer.field").BoundingRectangle.Top;
            Assert.True(low > high, "the composer of a thread is lower");
            var seen = new List<string>();
            var last = 0L;
            foreach (var (at, picture) in frames)
            {
                using (picture)
                {
                    var file = Path.Combine(Environment.GetEnvironmentVariable("FONDATION_UI_SHOTS") ?? Path.GetTempPath(), $"travel-{at:0000}.png");
                    picture.ToFile(file);
                    var size = new FileInfo(file).Length;
                    // Only what changed is kept.
                    if (Math.Abs(size - last) < 300) File.Delete(file);
                    else seen.Add($"{at}");
                    last = size;
                }
            }
            Note($"animations were {animated}, composer from {high} to {low}, pictures at {string.Join(' ', seen)}");
            // The thread of a sub-agent says whose it is.
            app.Click(Agent);
            Thread.Sleep(1000);
            AppDriver.Shot("subagent-thread", app.Window);
        });
    }

    [UiFact]
    public async Task Text_is_read_selected_and_copied()
    {
        await PrepareAsync(60);
        using var app = new AppDriver();
        app.Window.Patterns.Window.Pattern.SetWindowVisualState(FlaUI.Core.Definitions.WindowVisualState.Maximized);
        Guard(app, () =>
        {
            app.Click(Text);
            app.MouseClick("fd.panel.hide");
            Thread.Sleep(2500);
            foreach (var mode in new[] { "Light", "Dark" })
            {
                app.SetMode(mode);
                foreach (var (part, name) in new[] { (100.0, "end"), (50, "middle"), (0, "top") })
                {
                    app.ScrollTo("fd.thread.scroll", part);
                    Thread.Sleep(900);
                    AppDriver.Shot($"markdown-{name}-{mode.ToLowerInvariant()}", app.Window);
                }
            }
            // From the title of the reply down over the list, with the mouse, then Ctrl+C.
            app.ScrollTo("fd.thread.scroll", 0);
            Thread.Sleep(500);
            var from = AppDriver.Until("the title of the reply", () => app.Window.FindFirstDescendant(c => c.ByName("The cart, read again"))).BoundingRectangle;
            var to = AppDriver.Until("a line of the list", () => app.Window.FindFirstDescendant(c => c.ByName("Keep the quantity"))).BoundingRectangle;
            Clipboard.Clear();
            AppDriver.DragTo(new(from.Left + 2, from.Top + from.Height / 2), new(to.Left + 60, to.Top + to.Height / 2));
            AppDriver.Shot("markdown-selection-dark", app.Window);
            AppDriver.Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.KEY_C);
            var text = AppDriver.Until("the copied text", Clipboard.Read);
            Note("copied: " + text.ReplaceLineEndings("|"));
            Assert.StartsWith("# The cart, read again", text);
            Assert.Contains("CartStore.merge", text);
            Assert.Contains("- Merge the two carts\n- Keep", text.ReplaceLineEndings("\n"));
        });
        app.Quit();
    }

    [UiFact]
    public async Task A_reply_grows_and_five_thousand_items_scroll()
    {
        await PrepareAsync(5000);
        using var app = new AppDriver();
        Guard(app, () =>
        {
            app.Click(Talk);
            Thread.Sleep(800);
            AppDriver.Dispatch(Turn(Talk, "run_talk", "/longturn 6")).GetAwaiter().GetResult();
            Thread.Sleep(2500);
            AppDriver.Shot("thread-writing", app.Window);
            AppDriver.Until("the end of the reply", () => app.Find(Talk).HelpText is "Done" or "", 90);
            Thread.Sleep(1000);
            AppDriver.Shot("thread-written", app.Window);
            app.Click(Long);
            AppDriver.Until("the figures", () => ReadLog().Any(l => l.Contains("perf done")), 240);
            AppDriver.Shot("thread-long", app.Window);
            foreach (var line in ReadLog().Where(l => l.Contains(" perf "))) Note(line);
            KeepLog();
        });
        app.Quit();
    }
}
