package app.fondation.android.ui.chats

import androidx.compose.runtime.Composable
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import app.fondation.android.R
import app.fondation.android.ui.components.LocalToasts
import app.fondation.android.ui.components.rememberVerifiedCopy
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import uniffi.fondation_client_core.ChatRow
import uniffi.fondation_client_core.ChatShelf
import uniffi.fondation_client_core.ChatStatus
import uniffi.fondation_client_core.ThreadView

/** Everything one chat can do, for its swipe buttons and its long-press menu. */
class RowActions(
    val settle: () -> Unit, val unsettle: () -> Unit, val pin: () -> Unit, val unpin: () -> Unit, val wake: () -> Unit, val snooze: () -> Unit,
    val copy: () -> Unit, val markUnread: () -> Unit, val archive: () -> Unit, val delete: () -> Unit, val menu: () -> List<MenuItem>,
)

@Composable
fun rememberRowActions(row: ChatRow, thread: ThreadView, state: ChatsState, ctl: ChatsController): RowActions {
    val context = LocalContext.current
    val toasts = LocalToasts.current
    val failed = context.getString(R.string.chats_copy_failed)
    val failedDetail = context.getString(R.string.chats_copy_failed_detail)
    val copy = rememberVerifiedCopy { toasts.failure(failed, failedDetail) }
    val vm = ctl.viewModel
    val one = listOf(row.id)
    fun firm(run: () -> Unit) = { ctl.swipeHaptic(); run() }
    val actions = object {
        val settle = firm { vm.settle(one) }
        val unsettle = firm { vm.unsettle(one) }
        val pin = firm { vm.pin(one) }
        val unpin = firm { vm.unpin(one) }
        val wake = firm { vm.wake(one) }
        val archive = { vm.archive(one) }
        val delete = { ctl.ask(ChatAsk.Delete(row.id, row.title)) }
    }
    val text: (Int) -> String = context::getString
    val simple = {
        buildList {
            add(if (row.pinned) MenuItem(text(R.string.chats_unpin), Sym.Unpin, run = actions.unpin) else MenuItem(text(R.string.chats_pin), Sym.Pin, run = actions.pin))
            add(MenuItem(text(R.string.chats_rename), Sym.NewChat) { ctl.ask(ChatAsk.Rename(row.id, row.title)) })
            if (!row.isWorking && !row.isAwaitingInput) add(MenuItem(text(R.string.chats_archive), Sym.Archive, run = actions.archive))
            add(MenuItem(text(R.string.chats_delete), Sym.Delete, destructive = true, run = actions.delete))
        }
    }
    val advanced = {

        buildList {
            when (row.shelf) {
                ChatShelf.SETTLED -> add(MenuItem(text(R.string.chats_unsettle), Sym.Undo, run = actions.unsettle))
                ChatShelf.SNOOZED -> add(MenuItem(text(R.string.chats_wake_now), Sym.Alarm, run = actions.wake))
                else -> {
                    if (row.status == ChatStatus.WOKE) add(MenuItem(text(R.string.chats_dismiss_woke), Sym.Alarm, run = actions.wake))
                    add(MenuItem(text(R.string.chats_settle), Sym.CheckCircle, run = actions.settle))
                }
            }
            if (row.shelf != ChatShelf.SETTLED) {
                val times = snoozeChoices(context).map { MenuItem(it.label, detail = it.time) { ctl.snooze(one, it.untilMs) } }
                add(MenuItem(text(R.string.chats_snooze), Sym.Clock, sub = times + MenuItem(text(R.string.chats_custom)) { ctl.ask(ChatAsk.CustomSnooze(one)) }))
            }
            add(if (row.pinned) MenuItem(text(R.string.chats_unpin), Sym.Unpin, run = actions.unpin) else MenuItem(text(R.string.chats_pin), Sym.Pin, run = actions.pin))
            add(MenuItem(text(R.string.chats_select), Sym.CheckCircle) { vm.select(setOf(row.id)) })
            add(MenuItem(text(R.string.chats_rename), Sym.NewChat) { ctl.ask(ChatAsk.Rename(row.id, row.title)) })
            add(MenuItem(text(R.string.chats_regenerate_title), Sym.Refresh) { vm.regenerateTitles(one) })
            add(MenuItem(text(R.string.chats_more), Sym.More, sub = more(row, thread, state, ctl, text, copy)))
            add(MenuItem(text(R.string.chats_delete), Sym.Delete, destructive = true, run = actions.delete))
        }
    }
    return RowActions(
        actions.settle, actions.unsettle, actions.pin, actions.unpin, actions.wake, { ctl.ask(ChatAsk.Snooze(row.id)) }, { copy(row.title) }, { vm.markUnread(one) },
        actions.archive, actions.delete, if (state.advanced) advanced else simple,
    )
}

private fun more(row: ChatRow, thread: ThreadView, state: ChatsState, ctl: ChatsController, text: (Int) -> String, copy: (String) -> Boolean): List<MenuItem> = buildList {
    val vm = ctl.viewModel
    val one = listOf(row.id)
    if (row.shelf != ChatShelf.SETTLED) add(groupItem(row, state, ctl, text))
    add(MenuItem(text(R.string.chats_mark_unread), Sym.MailUnread) { vm.markUnread(one) })
    add(MenuItem(text(R.string.chats_organize), Sym.IconLayers, sub = buildList {
        add(MenuItem(text(R.string.chats_move_to_project), Sym.Folder, enabled = !row.isWorking) { ctl.navigator.open(Route.WorkspaceFolder(row.id, changeProject = true)) })
        if (vm.canBecomeProject(thread)) add(MenuItem(text(R.string.chats_turn_into_project), Sym.FolderAdd, enabled = !row.isWorking) { vm.turnIntoProject(row.id) })
        if (row.shelf != ChatShelf.SNOOZED) add(MenuItem(text(R.string.chats_arrange), Sym.Menu) { ctl.navigator.open(Route.ArrangeThreads) })
        if (row.pinned && row.shelf != ChatShelf.SNOOZED) {
            val up = vm.pinnedStep(row.id, true)
            val down = vm.pinnedStep(row.id, false)
            add(MenuItem(text(R.string.chats_move_up), Sym.Send, enabled = up != null) { up?.let(vm::reorderPinned) })
            add(MenuItem(text(R.string.chats_move_down), Sym.ExpandDown, enabled = down != null) { down?.let(vm::reorderPinned) })
        }
    }))
    val branch = thread.branch
    val project = thread.projectId
    if (!branch.isNullOrEmpty() && project != null) add(MenuItem(text(R.string.chats_new_on_branch), Sym.Branch) { ctl.newChatOnBranch(project, branch) })
    add(MenuItem(text(R.string.chats_continue_elsewhere), Sym.ContinueElsewhere) { ctl.navigator.open(Route.Handoff(row.id)) })
    add(MenuItem(text(R.string.chats_copy_thread), Sym.Bubble) { copy(row.title) })
    add(MenuItem(text(R.string.chats_copy_id), Sym.Copy) { copy(row.id) })
    val never = thread.autoSettleDisabledAtMs != null
    add(MenuItem(text(R.string.chats_auto_settle), Sym.Timer, sub = listOf(
        MenuItem(text(R.string.chats_follow_settings), Sym.Check.takeIf { !never }) { vm.autoSettle(row.id, false) },
        MenuItem(text(R.string.chats_never), Sym.Check.takeIf { never }) { vm.autoSettle(row.id, true) },
    )))
    val excluded = row.id in state.extras.backupExcluded
    add(MenuItem(text(if (excluded) R.string.chats_include_backup else R.string.chats_exclude_backup), if (excluded) Sym.Backup else Sym.BackupOff) { vm.excludeFromBackup(row.id, !excluded) })
}

private fun groupItem(row: ChatRow, state: ChatsState, ctl: ChatsController, text: (Int) -> String): MenuItem {
    val names = state.list?.groupNames.orEmpty()
    val mine = row.groupName
    val new = MenuItem(text(R.string.chats_new_group_menu), Sym.Add) { ctl.ask(ChatAsk.NewGroup(row.id)) }
    if (mine == null && names.isEmpty()) return MenuItem(text(R.string.chats_add_to_group_new), Sym.GroupIndent) { ctl.ask(ChatAsk.NewGroup(row.id)) }
    val others = names.filter { it != mine }.map { n -> MenuItem(n) { ctl.viewModel.setGroup(listOf(row.id), n) } }
    val leave = MenuItem(text(R.string.chats_remove_from_group), Sym.Remove) { ctl.viewModel.setGroup(listOf(row.id), "") }
    return if (mine == null) MenuItem(text(R.string.chats_add_to_group), Sym.GroupIndent, sub = others + new)
    else MenuItem(text(R.string.chats_group), Sym.GroupIndent, sub = others + new + leave)
}
