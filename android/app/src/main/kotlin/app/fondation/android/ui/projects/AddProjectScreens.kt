package app.fondation.android.ui.projects

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.ui.components.ButtonKind
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.GroupedCard
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.PageTitle
import app.fondation.android.ui.components.PlainTextField
import app.fondation.android.ui.components.RowSeparator
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.ToggleRow
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.CloneTarget

/** Page of the assistant: one column that scrolls, 640 dp at most on a tablet. */
@Composable
private fun AssistantPage(title: String, onBack: () -> Unit, content: @Composable ColumnScope.() -> Unit) = FondationPage(onBack = onBack, title = { PageTitle(title) }) { padding ->
    Box(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(padding), Alignment.TopCenter) {
        Column(Modifier.widthIn(max = 640.dp).fillMaxWidth().padding(start = 16.dp, end = 16.dp, top = 12.dp, bottom = 40.dp), Arrangement.spacedBy(20.dp), content = content)
    }
}

@Composable
private fun Row(symbol: Sym, title: String, subtitle: String? = null, enabled: Boolean = true, chevron: Boolean = true, onClick: () -> Unit) {
    val c = Fondation.colors
    Row(
        Modifier.fillMaxWidth().clickable(enabled = enabled, role = Role.Button, onClick = onClick).heightIn(min = 56.dp).padding(horizontal = 16.dp, vertical = 12.dp),
        Arrangement.spacedBy(14.dp), Alignment.CenterVertically,
    ) {
        Box(Modifier.width(24.dp), Alignment.Center) { Symbol(symbol, 17, tint = if (enabled) c.fg else c.muted) }
        Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
            Text(title, style = Type.scaled(16), color = if (enabled) c.fg else c.muted)
            subtitle?.let { Text(it, style = Type.scaled(13), color = c.muted, maxLines = 2, overflow = TextOverflow.Ellipsis) }
        }
        if (chevron) Symbol(Sym.Forward, 13, tint = c.chevron)
    }
}

@Composable
private fun ErrorBox(text: String) {
    val c = Fondation.colors
    Text(
        text, Modifier.fillMaxWidth().background(c.danger.copy(alpha = 0.1f), RoundedCornerShape(14.dp)).padding(12.dp).semantics { liveRegion = LiveRegionMode.Assertive },
        style = Type.scaled(14), color = c.danger,
    )
}

@Composable
private fun CapsuleField(value: String, onValue: (String) -> Unit, hint: String, label: String, onDone: () -> Unit, mono: Boolean = false, focus: FocusRequester? = null) = Box(
    Modifier.fillMaxWidth().background(Fondation.colors.groupedCard, CircleShape).heightIn(min = 48.dp).padding(horizontal = 16.dp), Alignment.CenterStart,
) {
    PlainTextField(
        value, onValue, hint, Modifier.fillMaxWidth().then(focus?.let { Modifier.focusRequester(it) } ?: Modifier),
        style = if (mono) Type.scaled(15, design = FontDesign.Monospaced) else Type.scaled(16), action = ImeAction.Done, onAction = onDone, label = label,
    )
}

@Composable
private fun Primary(text: String, enabled: Boolean, busy: Boolean, onClick: () -> Unit) = CapsuleButton(text, onClick, Modifier.fillMaxWidth(), vertical = 14, enabled = enabled, busy = busy)

@Composable
private fun FieldTitle(text: String) = Text(text, Modifier.padding(start = 16.dp, bottom = 6.dp), style = Type.scaled(13, FontWeight.SemiBold), color = Fondation.colors.muted)

/** Where the project comes from. [threadId]: a thread that moves in it. */
@Composable
fun AddProjectScreen(viewModel: SourceViewModel, navigator: Navigator, threadId: String? = null) {
    val s by viewModel.state.collectAsStateWithLifecycle()
    val c = Fondation.colors
    AssistantPage(stringResource(R.string.title_add_project), navigator::back) {
        if (!s.hasShell || (threadId == null && s.tried && !s.online)) {
            Column(Modifier.fillMaxWidth().padding(top = 80.dp), Arrangement.spacedBy(10.dp), Alignment.CenterHorizontally) {
                Text(stringResource(R.string.project_no_environment), style = Type.scaled(18, FontWeight.Bold), color = c.fg)
                Text(stringResource(R.string.project_no_environment_detail), style = Type.scaled(14), color = c.muted, textAlign = TextAlign.Center)
                CapsuleButton(stringResource(R.string.add_computer), { navigator.open(Route.AddComputer()) }, kind = ButtonKind.Secondary, size = 15)
            }
            return@AssistantPage
        }
        if (!s.online) Column {
            FieldTitle(stringResource(R.string.title_computers))
            GroupedCard { Row(Sym.Computer, s.machine, stringResource(R.string.project_disconnected), enabled = false, chevron = false) {} }
        }
        val clone = s.online && s.canClone
        val cannotClone = stringResource(R.string.project_cannot_clone)
        GroupedCard {
            Row(Sym.Add, stringResource(R.string.title_new_project), stringResource(R.string.project_new_detail), s.online) { navigator.open(Route.NewProject) }
            RowSeparator(inset = 54)
            Row(Sym.FolderAdd, stringResource(R.string.title_local_folder), stringResource(if (s.canAdd) R.string.project_local_detail else R.string.project_cannot_add), s.online && s.canAdd) { navigator.open(Route.LocalFolder()) }
            RowSeparator(inset = 54)
            Row(Sym.Link, stringResource(R.string.project_git_url), if (s.canClone) stringResource(R.string.project_git_url_detail) else cannotClone, clone) { navigator.open(Route.CloneRepository(threadId = threadId)) }
            if (s.github) {
                RowSeparator(inset = 54)
                Row(Sym.Code, stringResource(R.string.project_github_repository), if (s.canClone) stringResource(R.string.project_github_detail) else cannotClone, clone) { navigator.open(Route.CloneRepository(github = true, threadId = threadId)) }
            }
        }
        if (s.probing) Box(Modifier.fillMaxWidth(), Alignment.Center) { Spinner() }
    }
}

@Composable
fun NewProjectScreen(viewModel: NewProjectViewModel, navigator: Navigator) {
    val s by viewModel.state.collectAsStateWithLifecycle()
    val focus = remember { FocusRequester() }
    val machine = s.machine ?: stringResource(R.string.project_this_environment)
    LaunchedEffect(viewModel) { viewModel.added.collect { navigator.shell.projectAdded(it) } }
    LaunchedEffect(Unit) { runCatching { focus.requestFocus() } }
    AssistantPage(stringResource(R.string.title_new_project), navigator::back) {
        s.error?.let { ErrorBox(it) }
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            val label = stringResource(R.string.project_name)
            CapsuleField(s.name, viewModel::onName, label, label, viewModel::create, focus = focus)
            val path = s.path
            val root = s.root
            Text(
                if (path != null) stringResource(R.string.project_creates, path, machine) else if (root != null) stringResource(R.string.project_goes_in, root, machine) else "",
                Modifier.padding(start = 16.dp), style = Type.scaled(13), color = Fondation.colors.muted,
            )
        }
        if (s.github) GroupedCard {
            ToggleRow(stringResource(R.string.project_publish), s.publish, viewModel::onPublish, detail = s.name.trim().ifEmpty { stringResource(R.string.project_your_account) })
        }
        Primary(stringResource(R.string.project_create), s.path != null, s.busy, viewModel::create)
        GroupedCard { Row(Sym.FolderAdd, stringResource(R.string.project_add_existing), stringResource(R.string.project_add_existing_detail), chevron = false, onClick = navigator::back) }
    }
    s.unpublished?.let { InfoAlert(stringResource(R.string.project_publish_failed), it.second, viewModel::openUnpublished) }
}

@Composable
fun LookupScreen(viewModel: LookupViewModel, github: Boolean, navigator: Navigator, onFound: (CloneTarget) -> Unit) {
    val s by viewModel.state.collectAsStateWithLifecycle()
    LaunchedEffect(viewModel) { viewModel.found.collect(onFound) }
    DisposableEffect(viewModel) { onDispose(viewModel::stop) }
    AssistantPage(stringResource(if (github) R.string.project_github else R.string.project_git_url), navigator::back) {
        s.error?.let { ErrorBox(it) }
        CapsuleField(
            s.input, viewModel::onInput, stringResource(if (github) R.string.project_repo_hint else R.string.project_url_hint),
            stringResource(if (github) R.string.project_github_repository else R.string.project_git_url), viewModel::submit,
        )
        Primary(stringResource(if (github) R.string.project_lookup else R.string.project_continue), s.input.isNotBlank(), s.looking, viewModel::submit)
    }
}

/** Local folder, folder of a thread, or place of a clone: a path, a button, and the folders of the machine. */
@Composable
fun FolderScreen(viewModel: FolderViewModel, use: FolderUse, navigator: Navigator) {
    val s by viewModel.state.collectAsStateWithLifecycle()
    val c = Fondation.colors
    LaunchedEffect(viewModel) {
        viewModel.done.collect {
            when (it) {
                is FolderDone.Project -> navigator.shell.projectAdded(it.id)
                is FolderDone.Moved -> navigator.replace(Route.AddProjectMoved(it.threadId))
                FolderDone.Folder -> navigator.back()
            }
        }
    }
    val title = when (use) {
        FolderUse.Add -> R.string.title_local_folder
        is FolderUse.Workspace -> if (use.changeProject) R.string.project_change_folder else R.string.project_choose_folder
        is FolderUse.Clone -> R.string.title_clone_destination
    }
    AssistantPage(stringResource(title), navigator::back) {
        s.error?.let { ErrorBox(it) }
        if (!s.canOperate && use !is FolderUse.Clone) ErrorBox(stringResource(if (use is FolderUse.Workspace) R.string.project_cannot_change_threads else R.string.project_cannot_add))
        when (use) {
            is FolderUse.Workspace -> if (s.machine.isNotEmpty()) Text(s.machine, style = Type.scaled(14), color = c.muted)
            is FolderUse.Clone -> Column(Modifier.padding(start = 4.dp), Arrangement.spacedBy(4.dp)) {
                Text(use.target.title, style = Type.scaled(16, FontWeight.SemiBold), color = c.fg, maxLines = 2, overflow = TextOverflow.Ellipsis)
                if (s.path.isNotEmpty()) Text(stringResource(R.string.project_clones_into, joined(s.path, use.target.name)), style = Type.scaled(13), color = c.muted)
            }
            FolderUse.Add -> Unit
        }
        Column {
            val label = stringResource(R.string.project_folder_path)
            FieldTitle(label)
            CapsuleField(s.path, viewModel::onPath, stringResource(R.string.project_folder_hint), label, viewModel::submit, mono = true)
        }
        val ready = when (use) {
            FolderUse.Add -> s.path.isNotBlank() && s.canOperate
            is FolderUse.Workspace -> s.path.isNotBlank() && s.online && s.canOperate
            is FolderUse.Clone -> s.path.isNotBlank() || s.clonedProject != null
        }
        Primary(folderAction(use, s), ready, s.busy, viewModel::submit)
        FolderBrowser(s, use is FolderUse.Clone, viewModel::onPath)
    }
    s.notAdded?.let { InfoAlert(stringResource(R.string.project_not_added), stringResource(R.string.project_not_added_detail, it), viewModel::warningSeen) }
}

@Composable
private fun folderAction(use: FolderUse, s: FolderState): String = stringResource(
    when (use) {
        FolderUse.Add -> R.string.title_add_project
        is FolderUse.Workspace -> R.string.project_use_folder
        is FolderUse.Clone -> when {
            s.busy -> if (s.clonedProject != null) R.string.project_moving else R.string.project_cloning
            s.clonedProject != null -> R.string.project_move
            use.threadId != null -> R.string.project_add_and_move
            else -> R.string.project_clone
        }
    },
)

/** The folders under the path of [s]; a tap goes in one. Also for the folders of a bot. */
@Composable
fun FolderBrowser(s: FolderState, cloning: Boolean, onPath: (String) -> Unit) {
    val c = Fondation.colors
    val l = s.listing
    Column {
        FieldTitle(stringResource(R.string.project_browse))
        if (!s.canBrowse) Text(stringResource(R.string.project_cannot_browse), Modifier.padding(start = 16.dp, bottom = 8.dp), style = Type.scaled(14), color = c.danger)
        if (l != null && !l.exists) Text(stringResource(if (cloning) R.string.project_no_folder_clone else R.string.project_no_folder), Modifier.padding(start = 16.dp, bottom = 8.dp), style = Type.scaled(14), color = c.muted)
        if (l == null) { if (s.loading) Box(Modifier.fillMaxWidth().padding(20.dp), Alignment.Center) { Spinner() } }
        else if (l.exists) {
            val shown = l.entries.take(MAX_FOLDERS)
            val parent = l.parent?.takeIf { it != l.path }
            if (parent != null || shown.isNotEmpty()) GroupedCard {
                if (parent != null) Row(Sym.Undo, "..", chevron = false) { onPath(parent) }
                shown.forEachIndexed { i, f ->
                    if (i > 0 || parent != null) RowSeparator(inset = 54)
                    Row(Sym.Folder, f.name) { onPath(f.path) }
                }
            }
        }
    }
}

private const val MAX_FOLDERS = 200
