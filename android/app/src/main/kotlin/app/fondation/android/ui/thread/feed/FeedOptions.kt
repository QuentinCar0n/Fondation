package app.fondation.android.ui.thread.feed

import app.fondation.android.data.SettingsStore
import uniffi.fondation_client_core.MarkdownModel
import uniffi.fondation_client_core.MarkdownOptions
import uniffi.fondation_client_core.MarkdownSkill
import uniffi.fondation_client_core.ProviderAccount
import uniffi.fondation_client_core.ProviderInfo
import uniffi.fondation_client_core.TimelineLayout
import uniffi.fondation_client_core.TimelineOptions
import uniffi.fondation_client_core.TimelineProvider
import uniffi.fondation_client_core.TimelineStreaming
import uniffi.fondation_client_core.TimelineTheme
import uniffi.fondation_client_core.TimelineToolCalls
import uniffi.fondation_client_core.WorkingIndicator
import uniffi.fondation_client_core.isAdvancedMode
import uniffi.fondation_client_core.mobileReplyStyle
import uniffi.fondation_client_core.themeSettings
import uniffi.fondation_client_core.timelineToolCalls

/** Keys the thread reads. The registry of the core knows them all. */
object ThreadKeys {
    const val TOOL_CALLS = "fondation.mobile.toolCalls"
    const val OPEN_AT_LAST_MESSAGE = "fondation.mobile.openThreadsAtLastUserMessage"
    const val SCROLL_POSITIONS = "fondation.scrollPositions.v1"
    const val WORD_WRAP = "pref.appearance.wordWrap"
    const val SKIP_CODE = "pref.readAloud.skipCode"
    const val TIME_FORMAT = "pref.timeFormat"
}

fun defaultTimelineOptions() = TimelineOptions(
    layout = TimelineLayout.MOBILE, theme = TimelineTheme.FONDATION, toolCalls = TimelineToolCalls.SHOW_ALL, streaming = TimelineStreaming.LIVE,
    workingIndicator = WorkingIndicator.AUTO, simpleMode = true, canOperate = true, providers = emptyList(), skills = emptyList(),
)

/** What the machine says of the accounts and the skills, for the names and the chips of a thread. */
data class ThreadCatalog(
    val providers: List<TimelineProvider> = emptyList(),
    val models: List<MarkdownModel> = emptyList(),
    val skills: List<SkillInfo> = emptyList(),
    /** False: this device may read the thread, not act on it. */
    val canOperate: Boolean = true,
    val canReadFiles: Boolean = true,
    /** The whole list, for the rules that read what a provider can do. */
    val all: List<ProviderInfo> = emptyList(),
    val accounts: List<ProviderAccount> = emptyList(),
)

data class SkillInfo(val name: String, val description: String, val path: String)

/** The settings of the phone and the catalog of the machine, as the core wants them. */
fun SettingsStore.feedSettings(catalog: ThreadCatalog): FeedSettings {
    val theme = themeSettings(state)
    return FeedSettings(
        timeline = defaultTimelineOptions().copy(
            theme = when (theme.theme) { "claude" -> TimelineTheme.CLAUDE; "codex" -> TimelineTheme.CODEX; else -> TimelineTheme.FONDATION },
            toolCalls = timelineToolCalls(text(ThreadKeys.TOOL_CALLS)),
            workingIndicator = workingIndicatorOf(theme.workingIndicator),
            simpleMode = !isAdvancedMode(state),
            canOperate = catalog.canOperate,
            providers = catalog.providers,
            skills = catalog.skills.map { it.name },
        ),
        markdown = MarkdownOptions(
            renderMath = mobileReplyStyle(state).renderMath,
            skills = catalog.skills.map { MarkdownSkill(it.name, it.path) }, models = catalog.models, linkModels = true,
        ),
    )
}

fun workingIndicatorOf(stored: String): WorkingIndicator =
    WorkingIndicator.entries.firstOrNull { it.name.equals(stored, ignoreCase = true) } ?: WorkingIndicator.AUTO
