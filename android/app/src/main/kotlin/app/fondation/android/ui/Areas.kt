package app.fondation.android.ui

import app.fondation.android.ui.agents.AgentsArea
import app.fondation.android.ui.appearance.AppearanceArea
import app.fondation.android.ui.approvals.ApprovalsArea
import app.fondation.android.ui.attachments.AttachmentsArea
import app.fondation.android.ui.automations.AutomationsArea
import app.fondation.android.ui.bots.BotsArea
import app.fondation.android.ui.botsettings.BotSettingsArea
import app.fondation.android.ui.browser.BrowserArea
import app.fondation.android.ui.chats.ChatsArea
import app.fondation.android.ui.composer.ComposerArea
import app.fondation.android.ui.environments.EnvironmentsArea
import app.fondation.android.ui.files.FilesArea
import app.fondation.android.ui.git.GitArea
import app.fondation.android.ui.health.HealthArea
import app.fondation.android.ui.help.HelpArea
import app.fondation.android.ui.home.HomeArea
import app.fondation.android.ui.issues.IssuesArea
import app.fondation.android.ui.message.MessageArea
import app.fondation.android.ui.notifications.NotificationsArea
import app.fondation.android.ui.pairing.ConnectArea
import app.fondation.android.ui.projects.ProjectsArea
import app.fondation.android.ui.pulls.PullRequestsArea
import app.fondation.android.ui.registry.AreaRegistry
import app.fondation.android.ui.relations.RelationsArea
import app.fondation.android.ui.remote.RemoteDesktopArea
import app.fondation.android.ui.settings.SettingsArea
import app.fondation.android.ui.shell.ShellArea
import app.fondation.android.ui.terminal.TerminalArea
import app.fondation.android.ui.thread.ThreadArea
import app.fondation.android.ui.usage.UsageArea
import app.fondation.android.ui.voice.VoiceArea
import app.fondation.android.ui.widgets.WidgetsArea
import app.fondation.android.ui.workflows.WorkflowsArea

/** Every area of the app. Each one is there from the start, so building a screen never touches this list. */
val allAreas = listOf(
    ShellArea, HomeArea, ChatsArea, ConnectArea, EnvironmentsArea, HelpArea, ProjectsArea,
    ThreadArea, MessageArea, ComposerArea, AttachmentsArea, ApprovalsArea, RelationsArea, NotificationsArea,
    SettingsArea, AppearanceArea, AgentsArea, VoiceArea, UsageArea,
    GitArea, PullRequestsArea, IssuesArea, FilesArea, TerminalArea, BrowserArea,
    BotsArea, BotSettingsArea, AutomationsArea, WorkflowsArea, WidgetsArea, HealthArea, RemoteDesktopArea,
)

fun appAreas() = AreaRegistry(allAreas)
