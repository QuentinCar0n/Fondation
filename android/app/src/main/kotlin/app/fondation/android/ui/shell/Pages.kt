package app.fondation.android.ui.shell

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.components.ButtonKind
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.EmptyState
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.PageTitle
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.registry.ScreenScope
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.isAdvancedMode

/** Detail column of a two column page before a row is chosen. */
enum class DetailKind { Chats, PullRequests, Issues, Settings }

@Composable
fun EmptyDetail(kind: DetailKind, onNewChat: () -> Unit = {}) {
    val simple = !rememberSetting { isAdvancedMode(state) }
    val (title, detail) = when (kind) {
        DetailKind.Settings -> R.string.select_setting to R.string.select_setting_detail
        DetailKind.PullRequests -> R.string.select_pull_request to R.string.select_pull_request_detail
        DetailKind.Issues -> R.string.select_issue to R.string.select_issue_detail
        DetailKind.Chats -> if (simple) R.string.select_chat to R.string.select_chat_detail else R.string.select_thread to R.string.select_thread_detail
    }
    Box(Modifier.fillMaxSize().background(Fondation.colors.screen).safeDrawingPadding()) {
        EmptyState(
            stringResource(title), symbol = Sym.SidebarLeft, message = stringResource(detail),
            action = if (kind == DetailKind.Chats) stringResource(R.string.new_chat) else null, onAction = onNewChat,
        )
        if (kind == DetailKind.Chats) PageTitle(stringResource(if (simple) R.string.tab_chats else R.string.threads), Modifier.padding(start = 64.dp, top = 14.dp))
    }
}

/** No machine was ever added: how to start. */
@Composable
fun NoEnvironments(onAdd: () -> Unit, modifier: Modifier = Modifier) = EmptyState(
    stringResource(R.string.no_environments), modifier.background(Fondation.colors.screen), message = stringResource(R.string.no_environments_detail),
    action = stringResource(R.string.add_computer), actionSymbol = Sym.Add, maxWidth = 430.dp, onAction = onAdd,
)

/** Every section of the navigation is hidden in the settings. */
@Composable
fun NoSections(onEdit: () -> Unit) {
    FondationPage(title = { PageTitle(stringResource(R.string.navigation)) }) {
        EmptyState(
            stringResource(R.string.sections_hidden), message = stringResource(R.string.sections_hidden_detail),
            action = stringResource(R.string.edit_navigation_tabs), onAction = onEdit,
        )
    }
}

@Composable
fun ScreenScope.NotFoundScreen() {
    val c = Fondation.colors
    Column(
        Modifier.fillMaxSize().background(c.screen).safeDrawingPadding().padding(horizontal = 24.dp, vertical = 32.dp),
        Arrangement.spacedBy(16.dp, Alignment.CenterVertically), Alignment.CenterHorizontally,
    ) {
        SelectionContainer {
            Text(stringResource(R.string.route_not_found), Modifier.semantics { heading() }, style = Type.scaled(30, FontWeight.Bold), color = c.fg, textAlign = TextAlign.Center)
        }
        CapsuleButton(stringResource(R.string.return_home), { navigator.shell.popToRoot(StackId.Chats) }, vertical = 14)
    }
}

/** After "Add project and move": the thread is in its new project. */
@Composable
fun ScreenScope.ThreadMovedScreen(route: Route.AddProjectMoved) {
    val c = Fondation.colors
    val shell by graph.repository.shell.collectAsStateWithLifecycle()
    val thread = shell?.activeThreads?.firstOrNull { it.id == route.threadId }
    val project = shell?.projects?.firstOrNull { it.id == thread?.projectId }?.name ?: stringResource(R.string.the_new_project)
    Column(
        Modifier.fillMaxSize().background(c.screen).safeDrawingPadding().padding(24.dp),
        Arrangement.spacedBy(12.dp, Alignment.CenterVertically), Alignment.CenterHorizontally,
    ) {
        Symbol(Sym.CheckCircle, 34, tint = c.emerald)
        Text(thread?.title?.ifBlank { null } ?: stringResource(R.string.thread), style = Type.scaled(18, FontWeight.Bold), color = c.fg, textAlign = TextAlign.Center)
        Text(stringResource(R.string.moved_to, project), style = Type.scaled(14), color = c.muted, textAlign = TextAlign.Center)
        CapsuleButton(stringResource(R.string.back_to_chat), { navigator.back() }, Modifier.padding(top = 6.dp), kind = ButtonKind.Secondary, size = 15)
    }
}
