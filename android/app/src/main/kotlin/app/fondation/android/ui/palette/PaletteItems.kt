package app.fondation.android.ui.palette

import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.thread.isRunningStatus
import uniffi.fondation_client_core.PaletteEntry
import uniffi.fondation_client_core.ShellView
import uniffi.fondation_client_core.commandPaletteMatches
import uniffi.fondation_client_core.monogram

sealed interface PaletteAction {
    data object Compose : PaletteAction
    data class NewThread(val projectId: String) : PaletteAction
    data object AddProject : PaletteAction
    data object Usage : PaletteAction
    /** The Settings home, or one page as a sheet. */
    data class Settings(val page: String? = null) : PaletteAction
    data class OpenThread(val threadId: String) : PaletteAction
    data object Triage : PaletteAction
    data object GroupByProject : PaletteAction
    data class Thread(val command: PaletteThreadCommand) : PaletteAction
}

enum class PaletteThreadCommand { Files, Agents, Terminal, Review, CopyReference, ShareWithGuest, ContinueElsewhere }

enum class PaletteKind { Command, Project, Thread }

data class PaletteItem(
    val id: String,
    val kind: PaletteKind,
    val title: String,
    val action: PaletteAction,
    val detail: String? = null,
    val symbol: Sym? = null,
    val monogram: String? = null,
    val terms: List<String> = emptyList(),
    /** Found in the text of a message: the words around it, and who wrote them. */
    val snippet: String? = null,
    val source: String? = null,
)

/** Everything the list depends on. */
data class PaletteContext(
    val shell: ShellView?,
    val advanced: Boolean,
    val groupsByProject: Boolean,
    val openThreadId: String?,
    /** The machine can triage and the app has the run to start: a row that does nothing is not shown. */
    val canTriage: Boolean = false,
)

private val AdvancedOnly = setOf(
    "threadRows", "environments", "scheduledTasks", "workflows", "groupByProject", "triage",
    "agents", "copyThreadReference", "shareWithGuest", "continueElsewhere",
)

private fun terms(words: String) = words.split(", ")

/** Commands, then projects, then threads, newest first (`MobileCommandPalette.items`). */
fun paletteItems(c: PaletteContext): List<PaletteItem> {
    val machine = c.shell?.environmentName.orEmpty()
    // A project a bot works in is not one of the user: the shell of the core does not list it.
    val projects = c.shell?.projects.orEmpty().filter { !it.isNoProject }
    val threads = c.shell?.activeThreads.orEmpty().filter { !it.isSideChat }
    val open = threads.firstOrNull { it.id == c.openThreadId }
    fun command(id: String, title: String, symbol: Sym, words: String, action: PaletteAction, detail: String? = null) =
        PaletteItem(id, PaletteKind.Command, title, action, detail, symbol, terms = terms(words))
    fun onThread(id: String, title: String, symbol: Sym, words: String, command: PaletteThreadCommand) =
        command(id, title, symbol, words, PaletteAction.Thread(command))
    val items = buildList {
        projects.firstOrNull { it.id == open?.projectId }?.let {
            add(command("newThread", "New thread in ${it.name}", Sym.NewChat, "new task, chat, create", PaletteAction.NewThread(it.id)))
        }
        add(command("newTask", if (c.advanced) "New thread in…" else "New chat in…", Sym.NewChat, "new task, chat, create, project", PaletteAction.Compose))
        add(command("addProject", "Add project", Sym.FolderAdd, "folder, clone, repository, git", PaletteAction.AddProject))
        add(command("settings", "Open settings", Sym.Settings, "preferences, configuration", PaletteAction.Settings()))
        add(command("appearance", "Appearance", Sym.Appearance, "theme, colors, dark, light", PaletteAction.Settings("Appearance")))
        add(command("threadRows", "Thread rows", Sym.AlignLeft, "customize, layout, sidebar, card, branch, worktree, environment, row height", PaletteAction.Settings("Thread rows")))
        add(command("environments", "Computers", Sym.Computer, "connections, server, remote", PaletteAction.Settings("Environments")))
        add(command("scheduledTasks", "Scheduled tasks", Sym.Clock, "schedule, automations, recurring", PaletteAction.Settings("Scheduled tasks")))
        add(command("usage", "Usage", Sym.UsageDetail, "limits, accounts, quota", PaletteAction.Usage))
        add(command("archive", "Archived chats", Sym.Archive, "restore, history", PaletteAction.Settings("Archive")))
        add(command("workflows", "Workflows", Sym.Workflow, "runs, questions, needs you", PaletteAction.Settings("Workflows")))
        add(
            command(
                "groupByProject", if (c.groupsByProject) "Stop grouping chats by project" else "Group chats by project", Sym.Folder,
                "toggle boring sidebar, boring sidebar, group by project, project folders, Boring sidebar (group by project)", PaletteAction.GroupByProject,
            ),
        )
        if (c.canTriage) add(command("triage", "Triage an issue", Sym.Triage, "triage, bug, issue, report, broken, debug, help, support", PaletteAction.Triage, "On $machine"))
        if (open != null) {
            add(onThread("files", "Go to file", Sym.FileSearch, "open, files, browse, search", PaletteThreadCommand.Files))
            add(onThread("agents", "Agents", Sym.Agents, "subagents, agents, workers", PaletteThreadCommand.Agents))
            add(onThread("terminal", "Open terminal", Sym.Terminal, "shell, console", PaletteThreadCommand.Terminal))
            add(onThread("review", "Review changes", Sym.Changes, "diff, git, pull request", PaletteThreadCommand.Review))
            add(onThread("copyThreadReference", "Copy PR link or thread", Sym.Link, "reference, clipboard", PaletteThreadCommand.CopyReference))
            add(onThread("shareWithGuest", "Share with guest", Sym.PersonAdd, "share, guest, invite, link, teammate", PaletteThreadCommand.ShareWithGuest))
            if (open.linkOrigin != "subagent" && !isRunningStatus(open.status)) {
                add(onThread("continueElsewhere", "Continue on another machine", Sym.ContinueElsewhere, "continue, move, hand off, handoff, machine, environment", PaletteThreadCommand.ContinueElsewhere))
            }
        }
        projects.forEach {
            add(
                PaletteItem(
                    "project:${it.id}", PaletteKind.Project, it.name, PaletteAction.NewThread(it.id), "New thread · $machine",
                    monogram = monogram(it.name), terms = listOf(it.rootPath, "new thread", "project"),
                ),
            )
        }
        threads.sortedByDescending { it.updatedAtMs }.forEach { t -> add(threadItem(t.id, c.shell!!)) }
    }
    return if (c.advanced) items else items.filter { it.id !in AdvancedOnly }
}

private fun threadItem(id: String, shell: ShellView): PaletteItem {
    val t = shell.activeThreads.first { it.id == id }
    val project = shell.projects.firstOrNull { it.id == t.projectId }?.name
    return PaletteItem(
        "thread:$id", PaletteKind.Thread, t.title.ifEmpty { "Untitled thread" }, PaletteAction.OpenThread(id),
        listOfNotNull(project, shell.environmentName.ifBlank { null }).joinToString(" · "), Sym.ChatsTab,
    )
}

/** A message that holds the query. */
data class MessageHit(val threadId: String, val snippet: String, val source: String?)

/** What the palette lists for a query, message hits last (8 at most, one per thread). */
fun paletteResults(query: String, context: PaletteContext, hits: List<MessageHit>): List<PaletteItem> {
    val items = paletteItems(context)
    if (query.isBlank()) return items.filter { it.id != "thread:${context.openThreadId}" }
    val found = commandPaletteMatches(query, items.map { PaletteEntry(it.id, it.title, it.detail, it.terms, it.kind == PaletteKind.Command) }).toSet()
    val matched = items.filter { it.id in found }
    val shell = context.shell
    if (query.trim().startsWith(">") || shell == null) return matched
    val messages = hits.distinctBy { it.threadId }
        .filter { h -> "thread:${h.threadId}" !in found && shell.activeThreads.any { it.id == h.threadId } }
        .take(8).map { threadItem(it.threadId, shell).copy(snippet = it.snippet, source = it.source) }
    return matched + messages
}
