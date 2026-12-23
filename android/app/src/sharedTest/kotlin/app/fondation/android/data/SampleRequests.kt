package app.fondation.android.data

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import uniffi.fondation_client_core.JsonResponse
import uniffi.fondation_client_core.ThreadView

/** Threads where an agent asks something. All of it is made up. */
object SampleRequests {
    private fun view(id: String, title: String) = ThreadView(
        id, "p1", title, "awaiting_input", 5, providerInstanceId = "claude-default", modelId = "claude-sonnet", runtimeMode = "supervised", runId = "run1", runStartedAtMs = System.currentTimeMillis() - 60_000,
    )

    private fun thread(id: String, title: String, ask: String, items: ThreadWriter.() -> Unit): FakeThread {
        val w = ThreadWriter(id)
        w.user(ask)
        w.items()
        return FakeThread(view(id, title), w.items)
    }

    private fun strings(vararg values: String) = JsonArray(values.map { JsonPrimitive(it) })

    val approvals: FakeThread get() = thread("approvals", "Clean the build", "Clean the build folder, then push.") {
        item("approval_request") { put("request_id", "a0"); put("title", "Run git status"); put("command", "git status --short"); put("decision", "approve_session") }
        item("approval_request") { put("request_id", "a1"); put("title", "Delete the old cache"); put("command", "rm -rf ~/old-cache"); put("decision", buildJsonObject { put("deny", buildJsonObject { put("feedback", "keep it") }) }) }
        item("approval_request") { put("request_id", "a2"); put("title", "Edit files"); put("command", "src/scheduler/queue.rs\nsrc/scheduler/steal.rs"); put("reason", "The queue and its test change together."); put("subagent_name", "Reviewer") }
        item("approval_request") {
            put("request_id", "a3"); put("title", "Remove build output and push the branch again")
            put("command", "cargo clean\nrm -rf target/debug\nrm -rf target/release\ngit add src/scheduler\ngit commit -m 'One queue per core'\ngit push --force origin scheduler")
        }
    }

    fun approval(command: String = "npm publish --tag next"): FakeThread =
        thread("approval", "Publish the package", "Publish the package.") { item("approval_request") { put("request_id", "a1"); put("title", "Publish on the registry"); put("command", command) } }

    val question: FakeThread get() = thread("question", "Pick a database", "Set up the storage.") {
        item("user_input_request") { put("request_id", "q0"); put("prompt", "Where do the logs go?"); put("answer", "In the data folder"); put("answer_attachments", buildJsonArray { add(asset("folders.png", "image/png")) }) }
        item("user_input_request") { put("request_id", "q1"); put("prompt", "Which **database** should the service use?"); put("options", strings("SQLite, one file", "PostgreSQL", "Keep what is there")) }
    }

    private fun asset(name: String, mime: String) = buildJsonObject { put("hash_blake3", "h-$name"); put("filename", name); put("mime", mime); put("size_bytes", 24_000) }

    private fun question(id: String, header: String, text: String, multi: Boolean, vararg options: Triple<String, String, String?>, more: JsonObjectBuilder.() -> Unit = {}) = buildJsonObject {
        put("id", id); put("header", header); put("question", text); put("multi_select", multi)
        put("options", buildJsonArray { options.forEach { (label, detail, preview) -> add(buildJsonObject { put("label", label); put("description", detail); preview?.let { put("preview", it) } }) } })
        more()
    }

    val form: FakeThread get() = thread("form", "New settings page", "Build the settings page.") {
        item("user_input_request") {
            put("request_id", "f0"); put("prompt", ""); put("answer", "The user dismissed the question without answering.")
            put("questions", buildJsonArray { add(question("x", "Scope", "Only the phone, or the tablet too?", false, Triple("Phone", "", null), Triple("Both", "", null))) })
        }
        item("user_input_request") {
            put("request_id", "f1"); put("prompt", ""); put("dismissible", true)
            put("questions", buildJsonArray {
                add(question("layout", "Layout", "Which layout do you want?", false, Triple("List", "One row per setting", "[ Theme      > ]\n[ Language   > ]"), Triple("Cards", "Groups in cards", null)))
                add(question("parts", "Content", "What goes on the first page?", true, Triple("Theme", "", null), Triple("Language", "", null), Triple("Account", "Name and photo", null)))
                add(question("name", "", "How should the page be called?", false))
            })
        }
    }

    val others: FakeThread get() = thread("others", "Everything else it asks", "Do what you must.") {
        item("proposed_plan") { put("title", "Plan"); put("markdown", "# One queue per core\n\n1. Split the **global queue**\n2. Let an idle core steal half of another\n3. Measure with `cargo bench`\n") }
        item("system_notice") { put("level", "mcp_sign_in"); put("message", "notion\nnotion needs a sign-in") }
        item("link_request") { put("request_id", "l1"); put("hint", "To run the tests on the other machine.") }
        item("feedback_request") {
            put("request_id", "b1"); put("prompt", "")
            put("preview", buildJsonObject { put("kind", "bug"); put("subject", "The terminal"); put("expected", "The output stays"); put("actual", "It is gone after a restart") })
            put("trace", buildJsonObject {
                put("turns", 2)
                put("entries", buildJsonArray {
                    add(buildJsonObject { put("type", "user"); put("turn", 2); put("length", 31); put("text", "Where is the output of the test?") })
                    add(buildJsonObject { put("type", "tool"); put("turn", 2); put("tool", "Bash"); put("outcome", "ok"); put("duration_ms", 2400) })
                })
            })
        }
        item("handoff_request") {
            put("request_id", "h1"); put("status", "pending"); put("target_env_id", "env_2"); put("reason", "The tests need a graphics card.")
            put("candidates", buildJsonArray {
                add(buildJsonObject { put("environment_id", "env_2"); put("label", "Studio mini"); put("linked", true); put("has_project", true); put("can_clone", false) })
                add(buildJsonObject { put("environment_id", "env_3"); put("label", "Old laptop"); put("linked", false); put("has_project", true); put("can_clone", false) })
            })
        }
    }

    /** What two sub-agents of a thread ask, as the machine lists it. */
    const val CHILDREN = """[
{"thread_id":"c1","title":"[Reviewer] Check the queue","item":{"id":"i1","kind":{"type":"approval_request","request_id":"r1","title":"Run the tests","command":"cargo test scheduler"}}},
{"thread_id":"c2","title":"Write the notes","item":{"id":"i2","kind":{"type":"user_input_request","request_id":"r2","prompt":"For which version are the notes?","options":["1.4","2.0"]}}}]"""

    /** A machine that answers these bodies by the end of the path; everything else is an empty object. */
    fun FakeCoreClient.answering(vararg bodies: Pair<String, String>) {
        val before = requestImpl
        requestImpl = { method, path, body -> bodies.firstOrNull { path.endsWith(it.first) }?.let { JsonResponse(200u, it.second, null, emptyList()) } ?: before(method, path, body) }
    }
}
