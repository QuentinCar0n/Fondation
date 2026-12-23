package app.fondation.android.ui.shell

import androidx.navigation3.runtime.NavKey
import kotlinx.serialization.Serializable

/** How a route comes on screen. */
enum class Presentation {
    /** On the stack it is opened from. */
    Push,
    /** Bottom sheet, half of the screen first. */
    MediumSheet,
    /** Bottom sheet of the whole height. */
    Sheet,
    /** Over the whole window. */
    Cover,
}

enum class BotTab { Today, Conversation, Screen, Journal, Settings }

enum class FilterKind { Author, Label, Assignee }

enum class PullRequestSheet { Reviewers, Labels, Review, Edit, Discussion, Merge }

/**
 * Every screen of the app. A route holds ids, never content: it is saved with the stack and comes
 * back after the system took the app out of memory. The area that owns a screen registers it in
 * its `<Area>Area.kt`; the graph itself does not change when a screen is built.
 */
@Serializable
sealed interface Route : NavKey {
    val presentation: Presentation get() = Presentation.Push

    // Chats: home, chats, thread
    /** A new chat pushed over the stack. The one at the root is [ChatsRoot]. */
    @Serializable data class Home(val projectId: String? = null) : Route
    @Serializable data object ChatsRoot : Route
    @Serializable data object ChatsList : Route
    @Serializable data class Thread(val threadId: String) : Route
    @Serializable data class Draft(val projectId: String? = null) : Route
    @Serializable data object ChooseProject : Route
    @Serializable data class CustomSnooze(val threadIds: List<String>) : MediumSheet
    @Serializable data object ArrangeThreads : FullSheet
    @Serializable data class BranchPicker(val projectId: String) : FullSheet
    @Serializable data object EnvironmentPicker : Route
    @Serializable data class Repositories(val projectId: String) : FullSheet
    @Serializable data class WorktreeSetup(val threadId: String) : MediumSheet

    // Connect, environments, help
    /** [link]: a pairing link that opened the app, shown in the field and never paired by itself. */
    @Serializable data class Pairing(val link: String? = null) : Route
    @Serializable data object Welcome : Cover
    @Serializable data object WhatsNew : FullSheet
    @Serializable data object Account : Route
    @Serializable data object SignIn : Route
    @Serializable data object DeviceApproval : Route
    @Serializable data object Profile : Route
    @Serializable data object ProfilePhoto : FullSheet
    @Serializable data object LinkMachine : FullSheet
    @Serializable data object SetUpConnect : FullSheet
    @Serializable data object PairingIntro : FullSheet
    @Serializable data object ScanCode : FullSheet
    /** Screen of the first version of the app: name, state and sign-out of the machine. */
    @Serializable data object Machine : Route
    @Serializable data object Environments : Route
    @Serializable data object AddComputer : FullSheet
    @Serializable data class Environment(val environmentId: String) : Route

    // Projects
    @Serializable data object AddProject : Route
    @Serializable data class AddProjectMove(val threadId: String) : Route
    @Serializable data class AddProjectMoved(val threadId: String) : Route
    @Serializable data object NewProject : Route
    @Serializable data class LocalFolder(val path: String? = null) : Route
    @Serializable data object CloneRepository : Route
    @Serializable data class CloneDestination(val source: String) : Route
    @Serializable data class WorkspaceFolder(val threadId: String, val changeProject: Boolean = false) : Route
    @Serializable data class Project(val projectId: String) : Route

    // Messages, attachments, composer
    @Serializable data class McpApp(val environmentId: String, val threadId: String, val itemId: String) : Route
    @Serializable data class ImageViewer(val threadId: String, val url: String) : Cover
    @Serializable data class DiagramViewer(val threadId: String, val itemId: String, val block: Int) : FullSheet
    @Serializable data class HtmlViewer(val threadId: String, val itemId: String, val block: Int) : Cover
    @Serializable data class VideoPlayer(val threadId: String, val url: String) : Cover
    @Serializable data class Quote(val threadId: String, val itemId: String) : MediumSheet
    @Serializable data class QuoteSource(val threadId: String, val itemId: String) : MediumSheet
    /** Model, effort and mode of a thread, or of the new chat when null. */
    @Serializable data class ThreadSettings(val threadId: String? = null) : FullSheet
    @Serializable data class AttachmentTray(val threadId: String? = null) : MediumSheet
    @Serializable data class AttachmentPreview(val attachmentId: String) : Cover
    @Serializable data class AttachmentDocument(val attachmentId: String) : FullSheet
    @Serializable data class ThreadContext(val threadId: String? = null) : FullSheet
    @Serializable data class McpSignIn(val threadId: String, val requestId: String) : FullSheet
    @Serializable data class LinkRequest(val threadId: String, val requestId: String) : FullSheet

    // Around a thread
    @Serializable data class BackgroundWork(val threadId: String) : MediumSheet
    @Serializable data class ThreadAgents(val threadId: String) : MediumSheet
    @Serializable data class SubagentWork(val threadId: String, val agentId: String) : FullSheet
    @Serializable data class QueuedMessages(val threadId: String) : MediumSheet
    @Serializable data class Handoff(val threadId: String) : FullSheet
    @Serializable data class LinkedThread(val threadId: String) : FullSheet
    @Serializable data class Goal(val threadId: String) : MediumSheet
    @Serializable data class GuestShare(val threadId: String) : MediumSheet
    @Serializable data class ThreadWorkspace(val threadId: String) : FullSheet

    // Notifications
    @Serializable data object NotificationInbox : FullSheet
    @Serializable data object NotificationHistory : Route

    // Settings
    /** The Settings home. A sheet on a phone, a tab on a tablet: open it with `ShellModel.openSettings`. */
    @Serializable data object Settings : Route
    /** A page of the settings registry, by its id ("Appearance", "Scheduled tasks"...). */
    @Serializable data class SettingsPage(val id: String) : Route
    @Serializable data object ThreadRowLayout : Route
    @Serializable data object ThreadRowShowAs : MediumSheet
    @Serializable data class ProviderAccount(val providerId: String, val accountId: String? = null) : FullSheet
    @Serializable data class VoiceProvider(val providerId: String) : Route
    @Serializable data object SavedDictations : Route
    @Serializable data class HelpArticle(val articleId: String) : Route

    // Git
    @Serializable data class GitOverview(val threadId: String) : FullSheet
    @Serializable data class GitBranches(val threadId: String) : FullSheet
    @Serializable data class GitCommit(val threadId: String) : FullSheet
    @Serializable data class GitConfirm(val threadId: String, val action: String) : MediumSheet
    @Serializable data class GitConflict(val threadId: String, val path: String) : FullSheet
    @Serializable data class Review(val threadId: String) : Route
    @Serializable data class ThreadPullRequests(val threadId: String) : FullSheet

    // Pull requests and issues
    @Serializable data object PullRequestList : Route
    @Serializable data class PullRequest(val projectId: String, val number: Long) : Route
    @Serializable data class PullRequestFiles(val projectId: String, val number: Long) : Route
    @Serializable data class PullRequestGuide(val projectId: String, val number: Long) : Route
    @Serializable data class PullRequestAction(val projectId: String, val number: Long, val sheet: PullRequestSheet) : FullSheet
    @Serializable data class PullRequestFilter(val kind: FilterKind) : FullSheet
    @Serializable data class ServerBrowser(val url: String) : Cover
    @Serializable data object IssueList : Route
    @Serializable data class Issue(val projectId: String, val number: Long) : Route
    @Serializable data class IssueEdit(val projectId: String, val number: Long) : FullSheet
    @Serializable data class IssueFilter(val kind: FilterKind) : FullSheet

    // Files, terminal, browser, devices
    @Serializable data class File(val threadId: String, val path: String) : Route
    @Serializable data class Terminal(val threadId: String, val terminalId: String? = null) : Route
    @Serializable data class TerminalOutput(val threadId: String, val terminalId: String) : FullSheet
    @Serializable data class Browser(val tabId: String? = null) : Route
    @Serializable data class LocalPreview(val url: String) : Route
    @Serializable data class Device(val deviceId: String) : Route
    @Serializable data class RemoteDesktop(val environmentId: String) : Cover

    // Usage
    @Serializable data object Usage : Route
    /** Usage limits, from the ring of the chats header. */
    @Serializable data object UsageLimits : Route
    @Serializable data class UsageAccount(val accountId: String) : Route

    // Bots
    @Serializable data class Bots(val newBot: Boolean = false) : Route
    @Serializable data class Bot(val botId: String, val tab: BotTab = BotTab.Conversation) : Route
    @Serializable data class BotIssue(val botId: String, val issueId: String) : MediumSheet
    @Serializable data object NewBot : FullSheet
    @Serializable data class BotSettings(val botId: String) : FullSheet
    @Serializable data class BotSettingsPage(val botId: String, val page: String) : Route
    @Serializable data class BotChannels(val botId: String) : Route
    @Serializable data class BotFolder(val botId: String) : FullSheet
    @Serializable data class BotMachine(val botId: String) : FullSheet
    @Serializable data class BotTeam(val roomId: String) : FullSheet

    // Automations and workflows
    @Serializable data object Automations : Route
    @Serializable data class Automation(val automationId: String) : Route
    @Serializable data object AutomationTemplates : FullSheet
    /** [taskId] null: a new task. */
    @Serializable data class TaskEditor(val taskId: String? = null) : FullSheet
    @Serializable data class TaskThreadPicker(val taskId: String? = null) : FullSheet
    @Serializable data class TaskBranchPicker(val projectId: String) : FullSheet
    @Serializable data class WebhookDeliveries(val taskId: String) : Route
    @Serializable data object Workflows : Route
    @Serializable data class Workflow(val runId: String) : Route
    @Serializable data class WorkflowStep(val runId: String, val stepId: String) : MediumSheet

    // Widgets, health
    /** [page]: empty, `onboarding`, `gallery` or a widget id (links `fondation://widgets/...`). */
    @Serializable data class Widgets(val page: String = "") : FullSheet
    @Serializable data class WidgetTemplate(val templateId: String) : FullSheet
    @Serializable data object Health : Route
    @Serializable data object HealthOptIn : FullSheet
    @Serializable data class HealthMetric(val metric: String) : Route

    /** A link or a saved route that names nothing. */
    @Serializable data class NotFound(val link: String) : Route
}

@Serializable sealed interface MediumSheet : Route { override val presentation get() = Presentation.MediumSheet }
@Serializable sealed interface FullSheet : Route { override val presentation get() = Presentation.Sheet }
@Serializable sealed interface Cover : Route { override val presentation get() = Presentation.Cover }

/** A chat takes the place of the new chat screen: coming back from it finds a fresh draft. */
val Route.leavesHome: Boolean
    get() = this is Route.Thread || this is Route.Draft || this is Route.Home || this is Route.ChooseProject
