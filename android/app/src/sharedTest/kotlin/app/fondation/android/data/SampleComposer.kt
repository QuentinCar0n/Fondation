package app.fondation.android.data

/** What a machine offers to a composer. All of it is made up. */
object SampleComposer {
    const val PROVIDERS = """[
{"instance_id":"claude-default","label":"Claude Code","driver_kind":"claude","available":true,"models":[{"id":"claude-opus-5-6","label":"Claude Opus 5.6","efforts":["low","medium","high","xhigh","max"],"default_effort":"medium"},{"id":"claude-opus-5-5","label":"Claude Opus 5.5"},{"id":"claude-sonnet-5-5","label":"Claude Sonnet 5.5","default_effort":"high"},{"id":"claude-sonnet","label":"Claude Sonnet"}]},
{"instance_id":"claude-work","label":"Work","driver_kind":"claude","available":true,"accent_color":"#0d9488","badge_label":"WK","models":[{"id":"claude-sonnet-5-5","label":"Claude Sonnet 5.5"}]},
{"instance_id":"codex-default","label":"Codex","driver_kind":"codex","available":true,"subscription_sharing":true,"models":[{"id":"gpt-6","label":"GPT-6","supports_fast_mode":true,"options":[{"id":"mode","label":"Mode","choices":[{"id":"std","label":"Standard"},{"id":"deep","label":"Deep"}]}]}]},
{"instance_id":"opencode","label":"OpenCode","driver_kind":"acp","brand":"opencode","available":true,"models":[{"id":"big","label":"Big Model","upstream":"Someone","agents":["build","plan"]}]},
{"instance_id":"gemini","label":"Gemini CLI","driver_kind":"acp","brand":"gemini","available":true,"models":[{"id":"gem","label":"Gem Pro"}]},
{"instance_id":"tool","label":"House Agent","driver_kind":"other","available":true,"models":[{"id":"h1","label":"House 1"}]}]"""
    const val CATALOG = """{"skills":[{"name":"release-notes","description":"Writes the notes of a version","scope":"project","path":"/s/release.md"},{"name":"review","description":"Reads a change","scope":"personal","path":"/s/review.md"}],"commands":[{"name":"init","description":"Prepares the project","scope":"provider","path":""}]}"""
    const val PATHS = """[{"path":"src/scheduler","kind":"directory"},{"path":"src/scheduler/queue.rs","kind":"file"},{"path":"docs/queue.md","kind":"file"}]"""
    const val PULLS = """[{"number":42,"title":"One queue per core","state":"open"},{"number":40,"title":"Faster start","state":"merged"},{"number":38,"title":"Try another allocator","state":"open","is_draft":true}]"""
    const val LIMITS = """{"pools":[{"driver":"claude","label":"Claude","accounts":[{"key":"a","label":"Work","windows":[{"id":"5h","label":"Session","used_percent":38,"window_minutes":300,"resets_at_ms":4102444800000},{"id":"7d","label":"Week","used_percent":81,"window_minutes":10080,"resets_at_ms":4102444800000}]}]}]}"""
    const val POLICY = """{"organization":"Acme","limits":{"maxRuntimeMode":"auto"}}"""

    val routes = arrayOf(
        "/api/providers" to PROVIDERS, "/api/composer/catalog" to CATALOG, "/paths" to PATHS, "/prs" to PULLS, "/api/usage/limits" to LIMITS,
        "/api/settings" to """{"follow_up_mode":"queue"}""", "/api/peers" to """[{"environment_id":"env_2","name":"Studio mini"}]""", "/api/dispatch" to "{}",
        "/provider-feedback" to """{"feedback_id":"fb_1204","vendor":"Anthropic"}""",
    )
}
