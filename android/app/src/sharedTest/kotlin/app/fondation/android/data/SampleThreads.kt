package app.fondation.android.data

import java.time.LocalDate
import java.time.ZoneId
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.ThreadView

/** Writes the items of a thread, one after the other. */
class ThreadWriter(private val threadId: String, private var ordinal: Long = 1, private var clock: Long = noon(0)) {
    val items = ArrayList<FakeItem>()
    private var run = 0

    fun day(before: Long) { clock = noon(before) }
    fun item(type: String, id: String = "$threadId-$ordinal", fields: JsonObjectBuilder.() -> Unit): FakeItem =
        FakeItem(id, ordinal++, "run$run", clock, type, fields).also { items += it; clock += 20_000 }

    fun user(text: String, id: String = "$threadId-$ordinal", fields: JsonObjectBuilder.() -> Unit = {}) { run++; item("user_message", id) { put("text", text); fields() } }
    fun reply(text: String, id: String = "$threadId-$ordinal", streaming: Boolean = false) = item("assistant_message", id) { put("text", text); put("streaming", streaming) }
    fun command(command: String, exit: Int? = 0) = item("command_execution") { put("command", command); put("command_id", "c$ordinal"); put("exit_code", exit); put("duration_ms", 1_200) }

    companion object {
        fun noon(daysAgo: Long): Long = LocalDate.now().minusDays(daysAgo).atTime(9, 41).atZone(ZoneId.systemDefault()).toInstant().toEpochMilli()
    }
}

/** Threads with every kind of row and of content, for the tests and the screenshots. All of it is made up. */
object SampleThreads {
    private fun view(id: String, title: String, status: String = "idle") =
        ThreadView(id, "p1", title, status, 5, providerInstanceId = "claude-default", modelId = "claude-sonnet", runtimeMode = "supervised")

    val MARKDOWN = """# Why the login test fails

The test does not wait for the **session cookie**: `login()` returns *before* it is written, see [the handler](src/auth/login.ts:42) and [the docs](https://example.com/docs).

## What I changed

- wait for the answer of `/session`
  - only in the test
- run the test fifty times
- [x] read the logs
- [ ] ask for a review

1. First the wait
2. Then the loop

> A test that sleeps is a test that fails later.

```ts
export async function login(page: Page, user: User) {
  await page.goto('/login')
  await page.fill('#email', user.email) // a long line that goes well past the end of the screen of a phone
  await page.waitForResponse('/session')
}
```

| Run | Before | After |
|:----|:------:|------:|
| 1 to 10 | 2 failed | 0 failed |
| 11 to 50 | 9 failed | 0 failed |

The odds of ten good runs by luck are \(0.8^{10} \approx 0.1\), and in general:

${"$$"}P(n) = (1 - p)^n${"$$"}

```mermaid
graph TD
  A[Open the page] --> B{Cookie there?}
  B -->|yes| C[Test goes on]
  B -->|no| D[Wait]
  D --> B
```

---

All green now."""

    /** The conversation of the first screenshot: folds, a reply with its bar, two days. */
    val talk: FakeThread get() {
        val w = ThreadWriter("t1", clock = ThreadWriter.noon(1))
        w.user("The login test fails one time in five. Can you find out why?")
        w.item("reasoning") { put("text", "I should read the test first, then the handler.") }
        w.command("npm test -- login")
        w.command("rg 'waitFor' src", exit = 1)
        w.item("file_change") { put("path", "src/auth/login.test.ts"); put("added", 4); put("removed", 1) }
        w.reply("The test does not wait for the session cookie:\n\n- `login()` returns before the cookie is written\n- the next request then goes out **without** it\n\n```ts\nawait page.waitForResponse('/session')\n```\n\nI can add this wait and run the test fifty times.", id = "first-reply")
        w.day(0)
        w.user("Yes, please. Then write what you did in the changelog, with the numbers.")
        w.command("npm test -- login --repeat 50")
        w.reply("Done: **50 runs, no failure**. The changelog has a new line under *Fixed*.", id = "last-reply")
        return FakeThread(view("t1", "Fix the flaky login test"), w.items)
    }

    val markdown: FakeThread get() {
        val w = ThreadWriter("md")
        w.user("Explain it all, with a table and a diagram.")
        w.reply(MARKDOWN, id = "long")
        return FakeThread(view("md", "Everything a reply can hold"), w.items)
    }

    /** One of each card. */
    val cards: FakeThread get() {
        val w = ThreadWriter("cards")
        w.user("Use \$release-notes and plan the work.\n" + (1..18).joinToString("\n") { "Point $it of the long message." })
        w.item("todo_list") { put("items", buildJsonArray { listOf("Read the code" to "completed", "Write the test" to "in_progress", "Open a pull request" to "pending").forEach { (t, s) -> add(buildJsonObject { put("title", t); put("status", s) }) } }) }
        w.item("subagent") { put("child_thread_id", "t2"); put("status", "completed"); put("title", "Review the change"); put("role", "Reviewer"); put("started_at_ms", 1_000); put("ended_at_ms", 91_000) }
        w.item("subagent_report") { put("child_thread_id", "t2"); put("title", "Review the change"); put("outcome", "done"); put("summary", "Two remarks, both **small**. The test is right.") }
        w.item("checkpoint") { put("checkpoint_id", "cp1"); put("git_ref", "3f2a91c"); put("added", 12); put("removed", 3) }
        w.item("compaction") { put("tokens_before", 180_000); put("tokens_after", 32_000) }
        w.item("system_notice") { put("level", "warning"); put("message", "The disk of this machine is almost full. Builds may fail until some space is free again on it.") }
        w.item("fork") { put("source_thread_id", "cards"); put("target_thread_id", "t4") }
        w.item("system_notice") { put("level", "fresh_session"); put("message", "New session") }
        w.user("Go on with the other account.")
        w.item("handoff") { put("from_provider", "claude-default"); put("to_provider", "codex-default"); put("from_model", "claude-sonnet"); put("to_model", "gpt-5") }
        w.item("created_thread") { put("child_thread_id", "t4"); put("title", "Summary of the scheduler chapter") }
        w.item("workflow_opening") {
            put("workflow", buildJsonObject {
                put("title", "Release check"); put("description", "Three agents look at the release."); put("script", "review()\ntest()")
                put("phases", buildJsonArray { add(buildJsonObject { put("title", "Review"); put("members", buildJsonArray { add(buildJsonObject { put("title", "Security"); put("status", "completed"); put("progress", "2 files") }) }) }) })
            })
        }
        w.item("secret_request") { put("request_id", "s1"); put("name", "NPM_TOKEN"); put("label", "npm token"); put("reason", "To publish the package.") }
        w.item("error") { put("code", "usage_limit"); put("message", "limit reached"); put("provider_instance_id", "claude-default") }
        return FakeThread(view("cards", "One of each card"), w.items)
    }

    /** What is not text: files, pictures, pages, a template, the messages of others. */
    val media: FakeThread get() {
        val w = ThreadWriter("media")
        fun file(hash: String, name: String, mime: String, size: Long) = buildJsonObject { put("hash_blake3", hash); put("filename", name); put("mime", mime); put("size_bytes", size) }
        w.user("Here are the captures and the report.") { put("attachments", buildJsonArray { add(file("shot.png", "shot.png", "image/png", 48_000)); add(file("r.pdf", "Quarterly report with a long name.pdf", "application/pdf", 1_240_000)); add(file("s.zip", "sources.zip", "application/zip", 9_000)) }) }
        w.reply("The chart first:\n\n![Runs per day](/work/chart.png)\n\nThen what I could not read:\n\n![Missing](/work/missing.png)\n\n![Voice note](/work/note.m4a)\n\n![The report](/work/report.pdf)", id = "pictures")
        w.user("Can it be a document?")
        w.reply("Yes:\n\n::artifact-template{artifact_kind=document display_name=\"Board memo\" skill_directory=/skills/memo skill_name=artifact-template-board-memo}\n\nAnd in Markdown:\n\n```markdown\n# Memo\n- one\n- two\n```", id = "template")
        w.user("Tests are green on main.") { put("sender", buildJsonObject { put("attribution", "agent"); put("label", "Reviewer"); put("thread_id", "t2") }) }
        w.item("html_visual") { put("title", "Load by hour"); put("height_px", 160); put("html", "<body style='background:#234;color:#fff;font:20px sans-serif'><p>A page of the agent</p></body>") }
        w.item("dynamic_tool") { put("name", "board"); put("server", "Kanban"); put("app_html", "<body style='background:#eef;font:18px sans-serif'><p>The board of the tool</p></body>") }
        w.item("reasoning") { put("text", "The board has three columns."); put("duration_ms", 1_200) }
        w.item("web_search") { put("query", "compose lazy column keys") }
        w.command("ls -la", exit = 2)
        w.reply("Here it is.", id = "end")
        return FakeThread(view("media", "Files, pictures and pages"), w.items)
    }

    /** What the other samples do not show: quotes, skills, senders, links of each kind, things that fail. */
    val extras: FakeThread get() {
        val w = ThreadWriter("extras")
        w.user("[Assistant quote](fondation-citation://v1/local/extras/reply?text=the%20cookie&start=4&end=14&prefix=See%20&suffix=%20now&comment=Which%20one%3F)\n\nUse \$release-notes for this.", id = "quoted")
        w.reply("Look at [the handler](src/auth/login.ts), at [the thread](fondation://thread/t3), at [the server](http://localhost:3000/) and run \$release-notes.\n\n![Nowhere](ftp://nowhere/x.png)\n\n```mermaid\npie\n  \"a\": 1\n```", id = "links")
        w.user("The night run is over.") { put("sender", buildJsonObject { put("attribution", "app") }) }
        w.item("handoff") { put("from_provider", "claude-default"); put("to_provider", "claude-default"); put("from_model", "claude-sonnet"); put("to_model", "claude-opus") }
        w.item("workflow_opening") { put("workflow", buildJsonObject { put("title", "Night"); put("script", (1..30).joinToString("\n") { "step($it)" }) }) }
        w.item("reasoning") { put("text", "Nothing else to say."); put("duration_ms", 900) }
        w.item("error") { put("code", "account_verification"); put("message", "Verify it\nmore of the raw text"); put("verification_url", "https://example.com/verify"); put("provider_instance_id", "claude-default") }
        return FakeThread(view("extras", "What is left"), w.items)
    }

    /** A turn that runs. [startedAgoMs]: for its timer. */
    fun running(items: (ThreadWriter) -> Unit, status: String = "running", startedAgoMs: Long = 134_000): FakeThread {
        val w = ThreadWriter("run")
        w.user("Run the whole suite, please.")
        items(w)
        return FakeThread(view("run", "The whole suite", status).copy(runId = "run1", runStartedAtMs = System.currentTimeMillis() - startedAgoMs), w.items)
    }

    /** [turns] questions with work and an answer: three items each, for the speed and the scroll. */
    fun long(turns: Int, earlier: Int = 0): FakeThread {
        val w = ThreadWriter("long", clock = ThreadWriter.noon(3))
        repeat(turns + earlier) { n ->
            w.user("Question number $n, about the scheduler and what it does under load?", id = "q$n")
            w.command("cargo test scheduler::case_$n")
            w.reply("Answer number $n. The scheduler keeps **one queue** per core:\n\n- a task goes to the queue of its core\n- an idle core takes half of the queue of another\n\nSee `queue_$n.rs` for the details of this case.", id = "a$n")
        }
        val cut = earlier * 3
        return FakeThread(view("long", "A long thread"), w.items.drop(cut), w.items.take(cut))
    }

    /** The client of [SampleData] with these threads. */
    fun client(vararg threads: FakeThread): FakeCoreClient = SampleData.client().apply {
        val known = SampleData.shell.activeThreads.filter { t -> threads.none { it.view.id == t.id } }
        shellValue = ShellView(environmentName = "Studio", projects = SampleData.shell.projects, activeThreads = threads.map { it.view } + known, settledCount = 3uL)
        threads.forEach { threadCalls.threads[it.view.id] = it }
    }
}
