package app.fondation.android.ui.chats

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyItemScope
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.onLongClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.UnsentTask
import app.fondation.android.ui.shell.PendingInsert
import app.fondation.android.data.LocalSettings
import app.fondation.android.data.SettingKeys
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.components.Chip
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.ListRow
import app.fondation.android.ui.components.LoadingCard
import app.fondation.android.ui.components.NO_PROJECT_ID
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.ButtonKind
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticMoment
import app.fondation.android.ui.theme.Haptics
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rgb
import uniffi.fondation_client_core.ChatAttention
import uniffi.fondation_client_core.ChatProject
import uniffi.fondation_client_core.ChatRow
import uniffi.fondation_client_core.ChatSections
import uniffi.fondation_client_core.ChatShelf
import uniffi.fondation_client_core.threadPressure
import uniffi.fondation_client_core.ChatStatus
import uniffi.fondation_client_core.ChatSwipe
import uniffi.fondation_client_core.ConnectionPhase
import uniffi.fondation_client_core.chatSwipes
import uniffi.fondation_client_core.threadRowLayout

private const val CHATS_KEY = "__chats__"
private const val PROJECTS_KEY = "section.projects"
private const val CHATS_PREVIEW = 5
private const val PROJECT_PREVIEW = 3
private const val SETTLED_PAGE = 25

/** What the rows ask of the page. */
class ChatsController(
    val viewModel: ChatsViewModel, val navigator: Navigator, val state: ChatsState, private val haptics: Haptics, private val graph: AppGraph, val ask: (ChatAsk) -> Unit, val openSearch: () -> Unit,
) {
    fun swipeHaptic() = haptics.play(HapticMoment.Swipe)
    fun open(row: ChatRow) {
        if (state.selection != null) return viewModel.toggle(row.id)
        viewModel.visited(row.id)
        navigator.openThread(row.id)
    }
    /** One issue opens; several are in the thread, which lists them. */
    fun openIssues(row: ChatRow) {
        val number = state.extras.issues[row.id].orEmpty().singleOrNull()?.number ?: return open(row)
        viewModel.visited(row.id)
        navigator.open(Route.Issue(row.projectId, number))
    }
    fun newChat(projectId: String) = navigator.shell.openDraft(projectId)
    /** The branch is checked out first, then the chat starts there. */
    fun newChatOnBranch(projectId: String, branch: String) {
        graph.launch { newChat.switchTo(projectId, branch) }
        newChat(projectId)
    }
    /** A draft opens where it was written; a chat that waits becomes a draft again. */
    fun openUnsent(t: UnsentTask) = graph.launch {
        val text = t.task?.let { tasks.takeBack(it) }
        navigator.shell.openDraft(t.projectId, text?.let { PendingInsert(null, t.projectId, it) })
    }
    fun filter(projectId: String?) = navigator.shell.filterProject(projectId)
    fun snooze(ids: List<String>, until: Long) {
        if (until <= System.currentTimeMillis()) return ask(ChatAsk.SnoozePast)
        swipeHaptic()
        viewModel.snooze(ids, until)
    }
}

fun LazyListScope.chatsContent(state: ChatsState, ctl: ChatsController, swipes: SwipeState, tablet: Boolean, opened: String?) {
    val searching = state.query.isNotBlank()
    val selecting = state.selection != null
    if (!tablet && !searching && !selecting && state.projectFilter == null) item("destinations") { Destinations(state, ctl) }
    val list = state.list
    if (list == null) {
        item("no-shell") { NoShell(state, ctl) }
        return
    }
    item("filters") { Filters(state, ctl, tablet) }
    val row: LazyListScope.(List<ChatRow>, RowPlace, String) -> Unit = { rows, place, prefix ->
        items(rows.size, { "$prefix:${rows[it].id}" }, { "row" }) { i -> ChatItem(rows[i], place, state, ctl, swipes, opened) }
    }
    when (val s = list.sections) {
        is ChatSections.Results -> row(s.rows, RowPlace.Flat, "q")
        is ChatSections.Project -> {
            item("project:${s.project.projectId}") { ProjectItem(s.project, ctl, folds = false) }
            row(s.project.rows, RowPlace.Project, "p")
        }
        is ChatSections.Organized -> {
            if (s.pinned.isNotEmpty()) {
                item("pinned") { SectionHeader(stringResource(R.string.chats_pinned)) }
                row(s.pinned, RowPlace.Flat, "pin")
            }
            if (tablet) chats(s.chats, ctl, tablet, row)
            projects(s.projects, ctl, tablet, row)
            if (!tablet) chats(s.chats, ctl, tablet, row)
        }
        is ChatSections.Flat -> {
            val folded = state.foldedGroups
            s.entries.forEach { e ->
                val group = e.group
                if (group == null) row(e.rows, RowPlace.Flat, "f") else {
                    item("group:$group") { GroupHeader(group, e.rows, group in folded, ctl) }
                    if (group !in folded) row(e.rows, RowPlace.Project, "g")
                }
            }
            shelf(state, R.string.chats_working, "working", ChatKeys.SHELF_WORKING, s.working.size) { row(s.working, RowPlace.Flat, "w") }
        }
    }
    shelf(state, R.string.chats_snoozed, "snoozed", ChatKeys.SHELF_SNOOZED, list.snoozed.size) { row(list.snoozed, RowPlace.Flat, "z") }
    shelf(state, R.string.chats_settled, "settled", ChatKeys.SHELF_SETTLED, list.settledCount.toInt()) {
        val shown = state.settledShown
        row(list.settled.take(shown), RowPlace.Flat, "s")
        val hidden = list.settled.size - shown
        if (hidden > 0) item("settled-more") {
            val n = minOf(hidden, SETTLED_PAGE)
            MoreRow(stringResource(R.string.chats_show_more, n), 20, { ctl.viewModel.showMoreSettled(SETTLED_PAGE) }, pluralStringResource(R.plurals.chats_show_more_spoken, n, n))
        }
    }
    if (list.archived.isNotEmpty()) {
        item("archived") { SectionHeader(stringResource(R.string.chats_archived)) }
        items(list.archived.size, { "a:${list.archived[it].threadId}" }) { i -> ArchivedHit(list.archived[i].threadId, list.archived[i].title, ctl, swipes) }
    }
    if (list.isEmpty) item("empty") { EmptyList(state, ctl) }
}

/** The count and the fold of a shelf. Its state is a setting. */
private fun LazyListScope.shelf(state: ChatsState, title: Int, key: String, setting: String, count: Int, content: LazyListScope.() -> Unit) {
    if (count == 0) return
    val open = setting in state.openShelves
    item("shelf:$key") {
        val settings = LocalSettings.current
        val name = stringResource(title)
        val low = name.lowercase()
        val spoken = stringResource(if (count == 1) R.string.chats_shelf_one else R.string.chats_shelf_other, count, low)
        val hint = stringResource(if (open) R.string.chats_shelf_collapse else R.string.chats_shelf_expand, low)
        SectionHeader(
            name, Modifier.combinedClickable(onClickLabel = hint) { settings.set(setting, !open) }.clearAndSetSemantics {
                contentDescription = spoken
                onClick(hint) { settings.set(setting, !open); true }
            },
            folded = !open, count = "$count",
        )
    }
    if (open) content()
}

private fun LazyListScope.chats(rows: List<ChatRow>, ctl: ChatsController, tablet: Boolean, row: LazyListScope.(List<ChatRow>, RowPlace, String) -> Unit) {
    if (rows.isEmpty()) return
    val state = ctl.state
    val folded = CHATS_KEY in state.folded
    item("chats") {
        FoldingHeader(stringResource(if (tablet) R.string.tab_chats else R.string.chats_recent), folded, { ctl.viewModel.toggleFold(ChatKeys.FOLDED, CHATS_KEY) }, { ctl.newChat(NO_PROJECT_ID) }) {
            if (!tablet) RecentMenu(ctl)
        }
    }
    if (folded) return
    row(if (state.showAllChats) rows else rows.take(CHATS_PREVIEW), RowPlace.Chats, "c")
    if (rows.size > CHATS_PREVIEW) item("chats-more") {
        MoreRow(if (state.showAllChats) stringResource(R.string.chats_show_less) else stringResource(R.string.chats_show_all, rows.size), 20, ctl.viewModel::toggleAllChats)
    }
}

private fun LazyListScope.projects(projects: List<ChatProject>, ctl: ChatsController, tablet: Boolean, row: LazyListScope.(List<ChatRow>, RowPlace, String) -> Unit) {
    if (projects.isEmpty()) return
    val state = ctl.state
    val folded = !tablet && PROJECTS_KEY in state.folded
    item("projects") {
        val title = stringResource(R.string.chats_projects)
        if (tablet) SectionHeader(title) else FoldingHeader(title, folded, { ctl.viewModel.toggleFold(ChatKeys.FOLDED, PROJECTS_KEY) }, null, projects.size)
    }
    if (folded) return
    projects.forEach { p ->
        item("project:${p.projectId}") { ProjectItem(p, ctl, folds = true) }
        if (p.projectId in state.folded) return@forEach
        row(p.rows.take(PROJECT_PREVIEW), RowPlace.Project, "p")
        if (p.rows.size > PROJECT_PREVIEW) item("project-more:${p.projectId}") { MoreRow(stringResource(R.string.chats_show_all, p.rows.size), 56, { ctl.filter(p.projectId) }) }
    }
}

/** Header that folds on a tap; a long press starts a chat there. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun FoldingHeader(title: String, folded: Boolean, onToggle: () -> Unit, onNew: (() -> Unit)?, count: Int? = null, trailing: @Composable androidx.compose.foundation.layout.RowScope.() -> Unit = {}) {
    var menu by remember { mutableStateOf(false) }
    val newChat = stringResource(R.string.new_chat)
    val expand = stringResource(R.string.chats_expand)
    val collapse = stringResource(R.string.chats_collapse)
    val stateText = stringResource(if (folded) R.string.chats_collapsed else R.string.chats_expanded)
    val items = listOfNotNull(
        onNew?.let { MenuItem(newChat, Sym.NewChat, run = it) }, MenuItem(if (folded) expand else collapse, if (folded) Sym.ExpandDown else Sym.ExpandUp, run = onToggle),
    )
    Box {
        SectionHeader(
            title, Modifier.combinedClickable(onLongClick = { menu = true }, onClick = onToggle).semantics {
                contentDescription = if (count == null) title else "$title, $count"
                stateDescription = stateText
                onNew?.let { run -> customActions = listOf(CustomAccessibilityAction(newChat) { run(); true }) }
            }, folded, trailing = trailing,
        )
        PagedMenu(menu, { menu = false }) { items }
    }
}

@Composable
private fun ChatAttention.words(): Pair<String, androidx.compose.ui.graphics.Color>? {
    val c = Fondation.colors
    return when (this) {
        ChatAttention.NEEDS_YOU -> stringResource(R.string.chats_needs_you) to c.warning
        ChatAttention.FAILED -> stringResource(R.string.chats_failed) to c.danger
        ChatAttention.WORKING -> stringResource(R.string.chats_working_word) to c.sky
        // A finished turn stays quiet on the project.
        ChatAttention.DONE -> null
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ProjectItem(p: ChatProject, ctl: ChatsController, folds: Boolean) {
    var menu by remember { mutableStateOf(false) }
    val folded = p.projectId in ctl.state.folded
    val attention = p.attention?.words()
    val spoken = listOfNotNull(p.name, stringResource(R.string.chats_project_count, p.rows.size), attention?.first, p.lastActivity).joinToString(", ")
    val stateText = stringResource(if (folded) R.string.chats_collapsed else R.string.chats_expanded)
    val newChat = stringResource(R.string.new_chat)
    val newChatIn = stringResource(R.string.chats_new_chat_in, p.name)
    val showAll = stringResource(R.string.chats_show_all_chats)
    val fold = stringResource(if (folded) R.string.chats_expand else R.string.chats_collapse)
    val toggle = { ctl.viewModel.toggleFold(ChatKeys.FOLDED, p.projectId) }
    val items = buildList {
        add(MenuItem(newChat, Sym.NewChat) { ctl.newChat(p.projectId) })
        if (folds) {
            add(MenuItem(showAll, Sym.List) { ctl.filter(p.projectId) })
            add(MenuItem(fold, if (folded) Sym.ExpandDown else Sym.ExpandUp, run = toggle))
        }
    }
    Box {
        ProjectHeader(
            p.projectId, p.name, attention?.second, folded.takeIf { folds },
            Modifier.combinedClickable(onLongClick = { menu = true }, onClick = { if (folds) toggle() }).clearAndSetSemantics {
                contentDescription = spoken
                role = androidx.compose.ui.semantics.Role.Button
                if (folds) { stateDescription = stateText; onClick(fold) { toggle(); true } }
                onLongClick { menu = true; true }
                customActions = listOfNotNull(
                    CustomAccessibilityAction(showAll) { ctl.filter(p.projectId); true }.takeIf { folds }, CustomAccessibilityAction(newChatIn) { ctl.newChat(p.projectId); true },
                )
            },
        )
        PagedMenu(menu, { menu = false }) { items }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun GroupHeader(name: String, rows: List<ChatRow>, folded: Boolean, ctl: ChatsController) {
    var menu by remember { mutableStateOf(false) }
    val c = Fondation.colors
    val spoken = if (rows.size == 1) stringResource(R.string.chats_group_one, name) else stringResource(R.string.chats_group_other, name, rows.size)
    val stateText = stringResource(if (folded) R.string.chats_collapsed else R.string.chats_expanded)
    val rename = stringResource(R.string.chats_rename_group)
    val ungroup = stringResource(R.string.chats_ungroup)
    val quiet = rows.none { it.isWorking || it.status != null }
    val toggle = { ctl.viewModel.toggleFold(ChatKeys.FOLDED_GROUPS, name) }
    Box {
        SectionHeader(
            name, Modifier.combinedClickable(onLongClick = { menu = true }, onClick = toggle).semantics { contentDescription = spoken; stateDescription = stateText },
            folded, trailing = {
                Text("${rows.size}", style = Type.scaled(12, design = app.fondation.android.ui.theme.FontDesign.Monospaced), color = if (quiet) c.tertiary else c.muted)
                SymbolButton(Sym.More, stringResource(R.string.chats_group_actions, name), { menu = true }, size = 15, box = 44)
            },
        )
        PagedMenu(menu, { menu = false }) { listOf(MenuItem(rename, Sym.Edit) { ctl.ask(ChatAsk.RenameGroup(name)) }, MenuItem(ungroup, Sym.GroupIndent, destructive = true) { ctl.ask(ChatAsk.Ungroup(name)) }) }
    }
}

@Composable
private fun RecentMenu(ctl: ChatsController) {
    var open by remember { mutableStateOf(false) }
    val state = ctl.state
    val select = stringResource(if (state.selection != null) R.string.chats_cancel_selection else R.string.chats_select_chats)
    val recent = stringResource(R.string.chats_recent_searches)
    val clear = stringResource(R.string.chats_clear_history)
    Box {
        SymbolButton(Sym.FilterLines, stringResource(R.string.chats_recent_options), { open = true }, size = 14, box = 32, tint = Fondation.colors.fg)
        PagedMenu(open, { open = false }) {
            val history = ctl.viewModel.history()
            buildList {
                add(MenuItem(select, Sym.CheckCircle) { ctl.viewModel.select(if (state.selection == null) emptySet() else null) })
                if (state.advanced && history.isNotEmpty()) add(
                    MenuItem(recent, Sym.Clock, sub = history.map { q -> MenuItem(q) { ctl.openSearch(); ctl.viewModel.search(q) } } + MenuItem(clear, destructive = true, run = ctl.viewModel::clearHistory)),
                )
            }
        }
    }
}

@Composable
private fun Destinations(state: ChatsState, ctl: ChatsController) = Column(Modifier.padding(top = 4.dp)) {
    DestinationRow(Sym.Health, stringResource(R.string.chats_health), { ctl.navigator.open(Route.Health) })
    DestinationRow(Sym.Archive, stringResource(R.string.title_archived_chats), { ctl.navigator.open(Route.SettingsPage("Archive")) }, state.extras.archived.size.takeIf { it > 0 }?.toString())
    DestinationRow(Sym.Search, stringResource(R.string.search), ctl.openSearch)
}

/** Nothing of the machine is on the phone yet. */
@Composable
private fun NoShell(state: ChatsState, ctl: ChatsController) = Box(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 24.dp), Alignment.Center) {
    if (state.phase == ConnectionPhase.UNAVAILABLE) app.fondation.android.ui.pairing.FailureState(ctl.navigator, onRetry = ctl.viewModel::refresh)
    else LoadingCard(stringResource(R.string.loading_environments), stringResource(R.string.loading_environments_detail))
}

@Composable
private fun Filters(state: ChatsState, ctl: ChatsController, tablet: Boolean) {
    val filter = state.projectFilter
    val selecting = state.selection != null
    if (!state.advanced && filter == null && !selecting && !tablet) return
    val projects = state.list?.projects.orEmpty()
    val name = projects.firstOrNull { it.id == filter }?.name
    val all = stringResource(R.string.chats_all_projects)
    val clear = stringResource(R.string.chats_clear_filter)
    val clearHint = stringResource(R.string.chats_clear_filter_hint)
    Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(start = 20.dp, end = 20.dp, top = 4.dp, bottom = 8.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        if (state.advanced) {
            val label = stringResource(R.string.chats_filter_project)
            var open by remember { mutableStateOf(false) }
            Box {
                Chip(name ?: all, { open = true }, Modifier.semantics { contentDescription = label; stateDescription = name ?: all }, selected = filter != null, menu = true)
                PagedMenu(open, { open = false }) {
                    listOf(MenuItem(all, Sym.Check.takeIf { filter == null }) { ctl.filter(null) }) + projects.map { p -> MenuItem(p.name, Sym.Check.takeIf { filter == p.id }) { ctl.filter(p.id) } }
                }
            }
        }
        if (filter != null) {
            val spoken = Modifier.semantics { contentDescription = clear; stateDescription = name.orEmpty(); onClick(clearHint) { ctl.filter(null); true } }
            if (state.advanced) SymbolButton(Sym.ClearField, clear, { ctl.filter(null) }, spoken, size = 18)
            else Chip(name ?: stringResource(R.string.title_project), { ctl.filter(null) }, spoken, symbol = Sym.ClearField, selected = true)
        }
        if (state.advanced || selecting) {
            val label = stringResource(if (selecting) R.string.chats_cancel_selection else R.string.chats_select_threads)
            Chip(stringResource(R.string.chats_select), { ctl.viewModel.select(if (selecting) null else emptySet()) }, Modifier.semantics { contentDescription = label }, symbol = Sym.CheckCircle, selected = selecting)
        }
        if (tablet) {
            val n = state.extras.archived.size
            Chip(if (n > 0) stringResource(R.string.chats_archived_count, n) else stringResource(R.string.title_archived_chats), { ctl.navigator.open(Route.SettingsPage("Archive")) }, symbol = Sym.Archive)
        }
    }
}

@Composable
private fun EmptyList(state: ChatsState, ctl: ChatsController) {
    val c = Fondation.colors
    val q = state.query.trim()
    val project = state.list?.projects?.firstOrNull { it.id == state.projectFilter }?.name
    val (title, detail) = when {
        q.isNotEmpty() -> when (state.searchPhase) {
            SearchPhase.Pending -> R.string.chats_searching to stringResource(R.string.chats_searching_detail, q)
            SearchPhase.Failed -> R.string.chats_search_failed to stringResource(R.string.chats_search_failed_detail, q)
            else -> R.string.chats_no_results to stringResource(R.string.chats_no_results_detail, q)
        }
        state.projectFilter != null -> null to stringResource(R.string.chats_empty_project_detail)
        else -> R.string.chats_empty to stringResource(R.string.chats_empty_detail)
    }
    Column(Modifier.fillMaxWidth().padding(start = 40.dp, end = 40.dp, top = 40.dp), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally) {
        Symbol(if (q.isEmpty()) Sym.Chats else if (state.searchPhase == SearchPhase.Failed) Sym.Warning else Sym.Search, 28, tint = c.tertiary)
        Text(
            title?.let { stringResource(it) } ?: stringResource(R.string.chats_empty_project, project ?: stringResource(R.string.chats_this_project)),
            style = Type.scaled(17, androidx.compose.ui.text.font.FontWeight.SemiBold), color = c.fg, textAlign = TextAlign.Center,
        )
        Text(detail, style = Type.scaled(14), color = c.muted, textAlign = TextAlign.Center)
        if (q.isEmpty()) {
            if (state.projectFilter != null) LinkButton(stringResource(R.string.chats_reset_filters), { ctl.filter(null) }, size = 14)
            else CapsuleButton(stringResource(R.string.new_chat), { ctl.navigator.shell.compose() }, Modifier.padding(top = 6.dp), kind = ButtonKind.Secondary, size = 15)
        }
    }
}

@Composable
private fun LazyItemScope.ArchivedHit(id: String, title: String, ctl: ChatsController, swipes: SwipeState) {
    val c = Fondation.colors
    val spoken = stringResource(R.string.chats_archived_hit, title)
    val unarchive = stringResource(R.string.chats_unarchive)
    val run = { ctl.viewModel.unarchive(listOf(id)) }
    SwipeRow("a:$id", swipes, emptyList(), listOf(SwipeButton(Sym.Undo, SwipeTint.archive, unarchive, run)), Modifier.animateItem()) {
        ListRow(
            title, Modifier.semantics { contentDescription = spoken; customActions = listOf(CustomAccessibilityAction(unarchive) { run(); true }) }, symbol = Sym.Archive,
            value = stringResource(R.string.chats_archived), onClick = { ctl.viewModel.rememberSearch(); ctl.navigator.openThread(id) },
        )
    }
}

/** Colors under a swiped row, white symbols on them (the system colors of the Apple app). */
object SwipeTint {
    val settle = rgb(0x248A3D)
    val snooze = rgb(0xC93400)
    val archive = rgb(0x5856D6)
    val wake = rgb(0x0A6CFF)
    val pin = rgb(0x0F7D8C)
    val neutral = rgb(0x6E6E73)
    val delete = rgb(0xD70015)
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun LazyItemScope.ChatItem(row: ChatRow, place: RowPlace, state: ChatsState, ctl: ChatsController, swipes: SwipeState, opened: String?) {
    val shows = rememberSetting {
        val layout = threadRowLayout(text(ChatKeys.ROW_LAYOUT))
        RowShows("time" !in layout.hidden, "pullRequest" !in layout.hidden, text(ChatKeys.TITLE_FORM) == "wrap", "provider" !in layout.hidden)
    }
    val full = rememberSetting { text(ChatKeys.SWIPE_FULL) }
    val second = rememberSetting { text(ChatKeys.SWIPE_SECOND) }
    val thread = state.thread(row.id) ?: return
    val issues = state.extras.issues[row.id].orEmpty()
    val chosen = state.selection?.let { row.id in it }
    var menu by remember { mutableStateOf(false) }
    val rowActions = rememberRowActions(row, thread, state, ctl)
    val sides = remember(thread, state.advanced, full, second) { chatSwipes(thread, state.advanced, full, second, System.currentTimeMillis()) }
    val leading = sides.leading.map { swipeButton(it, row, rowActions) }
    val trailing = sides.trailing.map { swipeButton(it, row, rowActions) }
    val spoken = "${row.title}, ${row.statusLabel ?: row.time}"
    val hint = if (chosen == null) stringResource(R.string.chat_hint_offline) else stringResource(if (chosen) R.string.chat_hint_deselect else R.string.chat_hint_select)
    val issueAction = if (issues.isEmpty()) null else CustomAccessibilityAction(issueLabel(issues)) { ctl.openIssues(row); true }
    val isOpen = opened == row.id
    SwipeRow(row.id, swipes, leading, trailing, Modifier.animateItem(LocalMotion.current.snappy(), LocalMotion.current.snappy(), LocalMotion.current.snappy()), enabled = chosen == null) {
        ChatRowView(
            row, place, shows, issues, chosen,
            Modifier
                .then(if (isOpen) Modifier.padding(horizontal = 8.dp).background(Fondation.colors.selection, Shapes.row) else Modifier)
                .combinedClickable(onLongClick = { if (chosen == null) menu = true }, onClick = { ctl.open(row) })
                .semantics(mergeDescendants = true) {
                    contentDescription = spoken
                    selected = isOpen || chosen == true
                    onClick(hint) { ctl.open(row); true }
                    if (chosen == null) customActions = listOfNotNull(issueAction) + (leading + trailing).map { b -> CustomAccessibilityAction(b.spoken) { b.run(); true } }
                },
            otherProvider = state.shell?.projects?.firstOrNull { it.id == row.projectId }?.defaultProviderInstanceId?.ifEmpty { null }.let { it != null && it != row.providerInstanceId },
            // Only a chat at work can be the one that weighs.
            pressure = state.extras.pressure?.takeIf { row.isWorking }?.let { threadPressure(it, row.id) },
            onIssues = { ctl.openIssues(row) }, onPullRequest = { n -> ctl.navigator.shell.showPullRequest(row.projectId, n) },
        )
        PagedMenu(menu, { menu = false }, rowActions.menu)
    }
}

@Composable
private fun swipeButton(kind: ChatSwipe, row: ChatRow, a: RowActions): SwipeButton {
    val said = @Composable { verb: Int -> stringResource(R.string.chats_spoken_action, stringResource(verb), row.title) }
    return when (kind) {
        ChatSwipe.SETTLE -> SwipeButton(Sym.Check, SwipeTint.settle, said(R.string.chats_settle), a.settle)
        ChatSwipe.UNSETTLE -> SwipeButton(Sym.Undo, SwipeTint.neutral, said(R.string.chats_unsettle), a.unsettle)
        ChatSwipe.PIN -> SwipeButton(Sym.Pin, SwipeTint.pin, said(R.string.chats_pin), a.pin)
        ChatSwipe.UNPIN -> SwipeButton(Sym.Unpin, SwipeTint.pin, said(R.string.chats_unpin), a.unpin)
        ChatSwipe.COPY_THREAD -> SwipeButton(Sym.Copy, SwipeTint.neutral, said(R.string.chats_copy_thread), a.copy)
        ChatSwipe.MARK_UNREAD -> SwipeButton(Sym.MailUnread, SwipeTint.wake, said(R.string.chats_mark_unread), a.markUnread)
        ChatSwipe.SNOOZE -> SwipeButton(Sym.Clock, SwipeTint.snooze, stringResource(R.string.chats_spoken_snooze, row.title), a.snooze)
        ChatSwipe.WAKE -> SwipeButton(Sym.Alarm, SwipeTint.wake, stringResource(R.string.chats_spoken_wake, row.title), a.wake)
        ChatSwipe.ARCHIVE -> SwipeButton(Sym.Archive, SwipeTint.archive, said(R.string.chats_archive), a.archive)
        ChatSwipe.DELETE -> SwipeButton(Sym.Delete, SwipeTint.delete, said(R.string.chats_delete), a.delete)
    }
}

/** "Snooze until", after a swipe. */
@Composable
fun SnoozeSheet(onSnooze: (SnoozeChoice) -> Unit, onCustom: () -> Unit, onCancel: () -> Unit) {
    val context = LocalContext.current
    val choices = remember { snoozeChoices(context) }
    Column(Modifier.fillMaxWidth().navigationBarsPadding().padding(bottom = 12.dp)) {
        SheetHeader(stringResource(R.string.chats_snooze_until), leading = { LinkButton(stringResource(R.string.cancel), onCancel, Modifier.padding(start = 8.dp)) })
        choices.forEach { ListRow(it.label, value = it.time, onClick = { onSnooze(it) }) }
        ListRow(stringResource(R.string.chats_custom), onClick = onCustom)
    }
}
